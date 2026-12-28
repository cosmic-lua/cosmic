--- `cosmic tailscale proxy` (cmd/cosmic/tailnet.tl)'s command line, with
--- the node and server stood in for: what a line asks for, and what it
--- refuses before a node starts.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local TailKey = require("cosmic.tailnet.key")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local NetProxy = require("cosmic.net.proxy")
local Proxy = require("cosmic.tailnet.proxy")
local tailnet = require("cmd.cosmic.tailnet")
local bare = require("internal.build.bare")
local type shared = require("cmd.cosmic.tailnet_run")
local Help = require("cmd.cosmic.help.tailscale")
local verb_spec = require("cmd.cosmic.verb_spec")
local Test = require("cosmic.test")
local Failure = require("cosmic.failure")

Test.policy{ loopback = { "127.0.0.1" }, profiles = { "system" } }

--- The machine a run stands in: macOS or not, the file of Chrome's
--- policy that sets a proxy, the programs on PATH, and the passwords kept.
local record Host
  darwin?: boolean
  forced?: string
  programs?: {string}
  secrets?: mut {string: string}
  last?: string
  --- Whether the command is in a `run`.
  inside?: boolean
  --- Whether the environment names a proxy of this machine.
  proxied?: boolean
  --- What the node complains of once it runs.
  peer_says?: string
end

--- A run of `argv` with `files` to read: its exit code, the plan it
--- served (nil where it served none) and its complaints.
local function run(argv: {string}, files?: {string: string}, host?: Host): integer, tailnet.Plan?, string
  local h: Host = host or {}
  local said: mut {string} = {}
  local served: tailnet.Plan? = nil
  local io: tailnet.Io = {
    err = function(line: string) said[#said + 1] = line end,
    read = function(path: string): string?, string
      local text = (files or {})[path]
      if text == nil then return nil, path .. ": No such file or directory" end
      return text, ""
    end,
    data_dir = function(): string?, string return "/home/u/.local/share/cosmic", "" end,
    last = function(): string? return h.last end,
    launch = function(node: shared.Node, words: {string}, err: function(line: string)): integer
      if h.peer_says ~= nil then err(h.peer_says) end
      local line = "launch " .. node.hostname .. " " .. table.concat(words, "|")
      said[#said + 1] = line
      return 7
    end,
    inside = function(): boolean return h.inside == true end,
    join = function(state: string?, to: string, port: integer, err: function(line: string)): integer
      if h.peer_says ~= nil then err(h.peer_says) end
      local line = ("join %s %s %d"):format(state or "inside", to, port)
      said[#said + 1] = line
      return bare.ok
    end,
    forward = function(node: shared.Node, routes: {shared.Route}, err: function(line: string)): integer
      if h.peer_says ~= nil then err(h.peer_says) end
      local line = "forward " .. node.hostname
      for _, r in ipairs(routes) do
        line = line .. (" %d=%s %d"):format(r.at, r.host, r.port)
      end
      said[#said + 1] = line
      return bare.ok
    end,
    proxied = function(_: string): boolean return h.proxied == true end,
    exec = function(node: shared.Node?, to: string, port: integer, words: {string}, _: function(line: string)): integer
      local by = if node ~= nil then node.hostname else "the proxy" end
      said[#said + 1] = ("exec by %s %s %d %s"):format(by, to, port, table.concat(words, "|"))
      return 7
    end,
    machine = function(node: shared.Node, port: integer, _: function(line: string)): integer
      said[#said + 1] = ("machine %s %d %s %s"):format(node.hostname, port, node.state or "no state",
        if node.control_key ~= nil then "with a key" else "with no key" end)
      return bare.ok
    end,
    serve = function(plan: tailnet.Plan, err: function(line: string)): integer
      served = plan
      if h.peer_says ~= nil then err(h.peer_says) end
      return bare.ok
    end,
    secret = function(path: string): string?, string
      local kept = h.secrets or {}
      kept[path] = kept[path] or "made-at-random"
      return kept[path], ""
    end,
    find = function(name: string): string?
      for _, p in ipairs(h.programs or {}) do
        if p:match("[^/]*$") == name then return p end
      end
      return nil
    end,
    snap = function(path: string): string?
      return if path:find("^/snap/") ~= nil then "/home/u/snap/chromium/common" else nil end
    end,
    policy = function(path: string): string?
      if h.forced ~= nil and path:find("google-chrome", 1, true) ~= nil then return h.forced end
      return nil
    end,
    darwin = function(): boolean return h.darwin == true end,
    forced = function(domain: string, _: string): string?
      if h.forced ~= nil and h.forced:find(domain, 1, true) ~= nil then return h.forced end
      return nil
    end,
  }
  local code = verb_spec.run("tailscale", Help, argv, function(line: verb_spec.Read): integer
    return tailnet.run(line, io)
  end,
    function(_: string) end, io.err)
  return code, served, table.concat(said, "\n")
end

--- A node's complaint may repeat a peer's words, which reach the terminal escaped.
local function test_a_running_node_s_complaint_holds_nothing_a_terminal_acts_on()
  for _, words in ipairs({ { "proxy" }, { "run", "sh" }, { "connect", "a", "22" }, { "forward", "8080=a:80" } }) do
    local _, _, said = run({ "tailscale", table.unpack(words) }, nil,
      { peer_says = "cosmic: tailscale: a\27[2Kb", programs = { "/bin/sh" }, last = "node" })
    assert(said:find("a\\x1B[2Kb", 1, true) ~= nil and said:find("\27", 1, true) == nil, words[1]! .. (": %q"):format(said))
  end
end

local function test_defaults()
  local code, plan, said = run({ "tailscale", "proxy" })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "127.0.0.1:1080" and plan.listen.host == "127.0.0.1" and plan.listen.port == 1080)
  assert(plan.hostname == "cosmic-proxy" and plan.password == nil and not plan.ephemeral)
  assert(plan.state == "/home/u/.local/share/cosmic/tailnet/cosmic-proxy", plan.state)
end

local function test_options()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "[::1]:8080", "--hostname", "work-laptop",
    "--ephemeral", "--control-url", "https://hs.example",
    "--control-key", "mkey:" .. ("0a"):rep(32) })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "[::1]:8080" and plan.hostname == "work-laptop" and plan.ephemeral and plan.state == nil)
  assert(plan.control_url == "https://hs.example" and plan.control_key!.bytes == ("\n"):rep(32))
end

local function test_a_tunnel_is_read_before_the_node_starts()
  local config = "[Interface]\nPrivateKey = " .. Codec.base64(Key.generate("x25519").secret) .. "\nAddress = 10.77.0.2/32\n\n[Peer]\nPublicKey = " ..
    Codec.base64(Key.generate("x25519").public.bytes) .. "\nEndpoint = 127.0.0.1:9\nAllowedIPs = 10.77.0.0/16\n"
  local code, plan, said = run({ "tailscale", "proxy", "--wireguard", "home.conf" }, { ["home.conf"] = config })
  assert(code == 0 and plan ~= nil and plan.wireguard ~= nil and plan.wireguard.addresses[1] == "10.77.0.2", said)
  local code2, none, said2 = run({ "tailscale", "proxy", "--wireguard", "home.conf" }, { ["home.conf"] = "PrivateKey = hidden\n" })
  assert(code2 == bare.undone and none == nil and said2:find("home.conf", 1, true) ~= nil and said2:find("hidden", 1, true) == nil, said2)
  local code3, none3, said3 = run({ "tailscale", "proxy", "--wireguard", "gone.conf" })
  assert(code3 == bare.undone and none3 == nil and said3:find("No such file", 1, true) ~= nil, said3)
  local both = { "tailscale", "proxy", "--exit-node", "home", "--wireguard", "home.conf" }
  local code4, _, said4 = run(both, { ["home.conf"] = config:gsub("10%.77%.0%.0/16", "0.0.0.0/0") })
  assert(code4 == bare.refused and said4:find("one of the two", 1, true) ~= nil and run(both, { ["home.conf"] = config }) == 0, said4)
  assert(run({ "tailscale", "proxy", "--wireguard", "" }) == bare.refused and run({ "tailscale", "browse", "--wireguard", "x" }) == bare.refused)
end

local function test_an_exit_node_is_only_the_one_named()
  local _, plain = run({ "tailscale", "proxy" })
  assert(plain ~= nil and plain.exit_node == nil)
  local code, plan, said = run({ "tailscale", "browse", "--exit-node", "home" }, nil, { programs = { "/bin/chromium" } })
  assert(code == 0 and plan ~= nil and plan.exit_node == "home", said)
  local code2, none, said2 = run({ "tailscale", "proxy", "--exit-node", "" })
  assert(code2 == bare.refused and none == nil and said2:find("--exit-node takes a node", 1, true) ~= nil, said2)
end

local function test_off_loopback_needs_a_password()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080" })
  assert(code == bare.refused and plan == nil and said:find("give --password-file", 1, true) ~= nil, said)
  local code2, plan2, said2 = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080", "--password-file", "pw" },
    { pw = "sesame\n" })
  assert(code2 == 0 and plan2 ~= nil and plan2.password == "sesame", said2)
  local code3, _, said3 = run({ "tailscale", "proxy", "--password-file", "pw" }, { pw = "\n" })
  assert(code3 == bare.undone and said3:find("1 to 255 bytes", 1, true) ~= nil, said3)
  local code4, _, said4 = run({ "tailscale", "proxy", "--password-file", "missing" })
  assert(code4 == bare.undone and said4:find("missing", 1, true) ~= nil, said4)
end

local function test_refusals()
  for _, line in ipairs({
      { "tailscale", "proxy", "extra" },
      { "tailscale", "proxy", "--listen", "localhost:1080" }, { "tailscale", "proxy", "--listen", "127.0.0.1:0" },
      { "tailscale", "proxy", "--hostname", "a.b" }, { "tailscale", "proxy", "--ephemeral", "--state", "/s" },
      { "tailscale", "proxy", "--bogus" },
  }) do
    local code, plan, said = run(line)
    assert(code == bare.refused and plan == nil and said:find("usage: cosmic tailscale proxy", 1, true) ~= nil,
      table.concat(line, " ") .. ": " .. said)
  end
end

local function test_run_leaves_the_programs_words_alone()
  local git: Host = { programs = { "/usr/bin/git" }, last = "laptop" }
  local code, _, said = run({ "tailscale", "run", "git", "--version", "--state" }, nil, git)
  assert(code == 7 and said == "launch laptop /usr/bin/git|--version|--state", said)
  for _, line in ipairs({
      { "tailscale", "run", "--hostname", "other", "--", "git", "--", "x" },
      { "tailscale", "run", "--hostname=other", "git", "--", "x" },
  }) do
    local code2, _, said2 = run(line, nil, git)
    assert(code2 == 7 and said2 == "launch other /usr/bin/git|--|x", said2)
  end
  local code3, _, said3 = run({ "tailscale", "run", "nowhere" }, nil, git)
  assert(code3 == 127 and said3:find("no program nowhere", 1, true) ~= nil, said3)
  for _, line in ipairs({ { "tailscale", "run" }, { "tailscale", "run", "--" }, { "tailscale", "run", "--bogus", "git" },
      { "tailscale", "run", "--hostname" } }) do
    local code4, _, said4 = run(line, nil, git)
    assert(code4 == bare.refused and said4:find("usage: cosmic tailscale run", 1, true) ~= nil, said4)
  end
end

local function test_connect_takes_a_host_and_a_port()
  local code, _, said = run({ "tailscale", "connect", "hub", "22" }, nil, { last = "laptop" })
  assert(code == 0 and said == "join /home/u/.local/share/cosmic/tailnet/laptop hub 22", said)
  local wrong: {{string}} = { {}, { "hub" }, { "hub", "ssh" }, { "hub", "0" }, { "hub", "65536" }, { "hub", "22", "x" } }
  for _, words in ipairs(wrong) do
    local code2, _, said2 = run({ "tailscale", "connect", table.unpack(words) })
    assert(code2 == bare.refused and said2:find("usage: cosmic tailscale connect", 1, true) ~= nil, said2)
  end
end

--- In a `run`, `connect` goes through the run's proxy, unless the line
--- names a node.
local function test_connect_in_a_run()
  local host: Host = { last = "laptop", inside = true }
  local _, _, said = run({ "tailscale", "connect", "hub", "22" }, nil, host)
  assert(said == "join inside hub 22", said)
  local _, _, named = run({ "tailscale", "connect", "--state", "/s", "hub", "22" }, nil, host)
  assert(named == "join /s hub 22", named)
  local _, _, other = run({ "tailscale", "connect", "--hostname", "other", "hub", "22" }, nil, host)
  assert(other:find("/other hub 22$") ~= nil, other)
end

local function test_exec_leaves_the_commands_words_alone()
  local host: Host = { last = "laptop" }
  local lines: {{string}} = {
    { "exec", "mack", "sh", "-c", "a b", "--", "--port" }, { "exec", "--", "mack", "sh", "-c", "a b", "--", "--port" },
    { "exec", "mack", "--", "sh", "-c", "a b", "--", "--port" },
  }
  for _, line in ipairs(lines) do
    local code, _, said = run({ "tailscale", table.unpack(line) }, nil, host)
    assert(code == 7 and said == "exec by laptop mack 2676 sh|-c|a b|--|--port", said)
  end
  local _, _, dash = run({ "tailscale", "exec", "--port", "99", "mack", "-" }, nil, host)
  assert(dash == "exec by laptop mack 99 -", dash)
  local beside: Host = { last = "laptop", proxied = true }
  local _, _, near = run({ "tailscale", "exec", "mack", "sh" }, nil, beside)
  assert(near == "exec by the proxy mack 2676 sh", near)
  local _, _, named = run({ "tailscale", "exec", "--hostname=other", "mack", "sh" }, nil, beside)
  assert(named == "exec by other mack 2676 sh", named)
  local wrong: {{string}} = { {}, { "mack" }, { "mack", "--" }, { "", "sh" }, { "--port", "0", "mack", "sh" }, { "--bogus", "mack", "sh" } }
  for _, words in ipairs(wrong) do
    local code, _, said = run({ "tailscale", "exec", table.unpack(words) }, nil, host)
    assert(code == bare.refused and said:find("usage: cosmic tailscale exec", 1, true) ~= nil, said)
  end
end

local function test_machine_takes_a_node_and_a_port()
  local code, _, said = run({ "tailscale", "machine", "--hostname", "mack" })
  assert(code == 0 and said == "machine mack 2676 /home/u/.local/share/cosmic/tailnet/mack with no key", said)
  local key = TailKey.public_text("machine", Key.generate("x25519").public)
  local _, _, short = run({ "tailscale", "machine", "--ephemeral", "--port", "7", "--control-key", key })
  assert(short == "machine cosmic-proxy 7 no state with a key", short)
  local wrong: {{string}} = { { "mack" }, { "--port", "x" }, { "--control-key", "x" }, { "--ephemeral", "--state", "/s" } }
  for _, words in ipairs(wrong) do
    local code2, _, said2 = run({ "tailscale", "machine", table.unpack(words) })
    assert(code2 == bare.refused and said2:find("usage: cosmic tailscale machine", 1, true) ~= nil, said2)
  end
end

local function test_forward_takes_ports()
  local code, _, said = run({ "tailscale", "forward", "db:5432", "18080:wiki.example.ts.net:80", "[fd7a::1]:22",
    "2222:[fd7a::1]:22", "1:100.64.0.1:2" }, nil, { last = "laptop" })
  assert(code == 0 and said == "forward laptop 5432=db 5432 18080=wiki.example.ts.net 80 22=fd7a::1 22 " ..
      "2222=fd7a::1 22 1=100.64.0.1 2", said)
  for _, word in ipairs({ "db", "5432", "80:5432", "db:0", "db:65536", "0:db:1", "70000:db:1", ":5432", "a:b:1",
      "http://db:80", "fd7a::1:22", "" }) do
    local code2, _, said2 = run({ "tailscale", "forward", word })
    assert(code2 == bare.refused and said2:find("usage: cosmic tailscale forward", 1, true) ~= nil, word .. ": " .. said2)
  end
  assert(run({ "tailscale", "forward" }) == bare.refused)
end

--- The last hostname given is the default, but one of a state elsewhere
--- is not kept for a default.
local function test_the_last_hostname_is_the_default()
  local _, plan = run({ "tailscale", "proxy" }, nil, { last = "laptop" })
  assert(plan ~= nil and plan.hostname == "laptop" and plan.state == "/home/u/.local/share/cosmic/tailnet/laptop" and
      plan.kept ~= true)
  local _, given = run({ "tailscale", "proxy", "--hostname", "other" }, nil, { last = "laptop" })
  assert(given ~= nil and given.hostname == "other" and given.kept == true)
  local _, elsewhere = run({ "tailscale", "proxy", "--hostname", "other", "--state", "/s" })
  assert(elsewhere ~= nil and elsewhere.kept ~= true)
end

local function test_browse_on_macos()
  local secrets: mut {string: string} = {}
  local code, plan, said = run({ "tailscale", "browse" }, nil, { darwin = true, secrets = secrets })
  assert(code == 0 and plan ~= nil, said)
  local state = "/home/u/.local/share/cosmic/tailnet/cosmic-proxy"
  assert(plan.password == "made-at-random" and secrets[state .. "/proxy-password"] ~= nil, said)
  assert(not said:find("made-at-random", 1, true), "the password is never printed")
  assert(said:find(state .. "/proxy-password", 1, true) ~= nil, said)
  assert(table.concat(plan.browser!, " ") == "/usr/bin/open -na Google Chrome --args", table.concat(plan.browser!, " "))
  assert(plan.profile == state .. "/browser", plan.profile)
  local _, brave = run({ "tailscale", "browse", "--browser", "Brave Browser", "--password-file", "pw" },
    { pw = "sesame\n" }, { darwin = true, forced = "/Library/Managed Preferences/com.google.Chrome.plist" })
  assert(brave ~= nil and brave.password == "sesame" and brave.browser![3] == "Brave Browser")
end

local function test_browse_refusals()
  local code, plan, said = run({ "tailscale", "browse" }, nil,
    { darwin = true, forced = "/Library/Managed Preferences/com.google.Chrome.plist" })
  assert(code == bare.undone and plan == nil and said:find("sets the browser's proxy", 1, true) ~= nil, said)
  local code2, _, said2 = run({ "tailscale", "browse" }, nil, { programs = {} })
  assert(code2 == bare.undone and said2:find("no browser found", 1, true) ~= nil, said2)
  local code3, plan3, said3 = run({ "tailscale", "browse" }, nil, { programs = { "/usr/bin/chromium" } })
  assert(code3 == 0 and plan3 ~= nil and plan3.browser![1] == "/usr/bin/chromium", said3)
  local code4, _, said4 = run({ "tailscale", "browse", "--browser", "" }, nil, { darwin = true })
  assert(code4 == bare.refused and said4:find("--browser takes", 1, true) ~= nil and
      said4:find("usage: cosmic tailscale browse", 1, true) ~= nil, said4)
  local code5, _, said5 = run({ "tailscale", "browse", "--browser", "Brave Browser" }, nil,
    { darwin = true, forced = "/Library/Managed Preferences/com.brave.Browser.plist" })
  assert(code5 == bare.undone and said5:find("com.brave.Browser", 1, true) ~= nil, said5)
  local _, app = run({ "tailscale", "browse", "--browser", "/Applications/Chromium.app" }, nil, { darwin = true })
  assert(app ~= nil and app.browser![1] == "/usr/bin/open" and app.browser![3] == "/Applications/Chromium.app")
  local code6, _, said6 = run({ "tailscale", "browse" }, nil, { darwin = true, secrets = { [
    "/home/u/.local/share/cosmic/tailnet/cosmic-proxy/proxy-password"] = "\n" } })
  assert(code6 == bare.undone and said6:find("1 to 255 bytes", 1, true) ~= nil, said6)
  local secrets: mut {string: string} = {}
  local code7, _, said7 = run({ "tailscale", "browse", "--browser", "/nowhere/chrome" }, nil,
    { darwin = true, secrets = secrets })
  assert(code7 == bare.undone and said7:find("no browser found", 1, true) ~= nil, said7)
  assert(next(secrets) == nil, "a refused line makes no password")
end

local function test_browse_on_linux()
  local state <const> = "/home/u/.local/share/cosmic/tailnet/cosmic-proxy"
  local chrome <const> = "/etc/opt/chrome/policies/managed/corp.json"
  local _, first = run({ "tailscale", "browse" }, nil, { programs = { "/usr/bin/firefox", "/usr/bin/brave-browser" } })
  assert(first ~= nil and first.browser![1] == "/usr/bin/brave-browser" and first.profile == state .. "/browser")
  local _, fox = run({ "tailscale", "browse" }, nil, { programs = { "/usr/bin/firefox" } })
  assert(fox ~= nil and fox.browser![1] == "/usr/bin/firefox" and fox.profile == state .. "/firefox")
  local _, snap = run({ "tailscale", "browse" }, nil, { programs = { "/snap/bin/chromium" } })
  assert(snap ~= nil and snap.profile == "/home/u/snap/chromium/common/cosmic-tailnet/cosmic-proxy")
  -- One whose policy sets a proxy is passed over, and refused where it is named or alone.
  local _, other = run({ "tailscale", "browse" }, nil,
    { programs = { "/usr/bin/google-chrome", "/usr/bin/firefox" }, forced = chrome })
  assert(other ~= nil and other.browser![1] == "/usr/bin/firefox")
  for _, line in ipairs({ { "tailscale", "browse" }, { "tailscale", "browse", "--browser", "google-chrome" } }) do
    local code, _, said = run(line, nil, { programs = { "/usr/bin/google-chrome" }, forced = chrome })
    assert(code == bare.undone and said:find(chrome .. " sets the browser's proxy", 1, true) ~= nil, said)
  end
end

local function test_a_snap_is_known_by_its_program(tmp: string)
  local script, other, core = tmp .. "/chromium-browser", tmp .. "/google-chrome", tmp .. "/chromium"
  assert(Fs.write(script, "#!/bin/sh\nexec /snap/bin/chromium \"$@\"\n"))
  assert(Fs.write(other, "#!/bin/bash\nexec x\n"))
  assert(Fs.write(core, "\127ELF /snap/bin/chromium"))
  assert(tailnet.snap_of("/snap/bin/firefox", "/home/u") == "/home/u/snap/firefox/common")
  assert(tailnet.snap_of("/var/lib/snapd/snap/bin/brave", "/home/u") == "/home/u/snap/brave/common")
  assert(tailnet.snap_of(script, "/home/u") == "/home/u/snap/chromium/common")
  assert(tailnet.snap_of("/snap/bin/firefox_beta", "/home/u") == "/home/u/snap/firefox_beta/common")
  -- As on a real machine, where the snap's name is itself a link to snapd's program.
  assert(Fs.mkdirs(tmp .. "/snap/bin"))
  assert(Fs.symlink(core, tmp .. "/snap/bin/opera"))
  assert(tailnet.snap_of(tmp .. "/snap/bin/opera", "/home/u") == "/home/u/snap/opera/common")
  assert(Fs.symlink("/snap/bin/chromium", tmp .. "/link"))
  assert(tailnet.snap_of(tmp .. "/link", "/home/u") == "/home/u/snap/chromium/common")
  assert(Fs.write(tmp .. "/noted", "#!/bin/sh\n# unlike /snap/bin/firefox\nexec x\n"))
  assert(tailnet.snap_of(tmp .. "/noted", "/home/u") == nil)
  assert(tailnet.snap_of(other, "/home/u") == nil and tailnet.snap_of(core, "/home/u") == nil)
  assert(Env.with("HOME", "/home/u", function()
    assert(tailnet.standard.snap(script) == "/home/u/snap/chromium/common")
  end))
end

--- Each browser's own directories are read, and no other's.
local function test_a_policy_on_linux(tmp: string)
  local places: {{string}} = {
    { "/usr/bin/google-chrome", "/etc/opt/chrome/policies/managed", "ProxyMode" },
    { "/opt/google/chrome/chrome", "/etc/opt/chrome/policies/managed", "ProxySettings" },
    { "/usr/bin/chromium", "/etc/chromium/policies/managed", "ProxyServer" },
    { "/snap/bin/chromium", "/etc/chromium-browser/policies/managed", "ProxyMode" },
    { "/usr/bin/brave-browser", "/etc/brave/policies/managed", "ProxyMode" },
    { "/usr/bin/microsoft-edge-stable", "/etc/opt/edge/policies/managed", "ProxyMode" },
    { "/usr/bin/vivaldi-stable", "/etc/vivaldi/policies/managed", "ProxyMode" },
    { "/usr/bin/vivaldi", "/etc/chromium/policies/managed", "ProxyMode" },
    { "/usr/bin/firefox", "/etc/firefox/policies", "Proxy" },
    { "/usr/bin/firefox", "/usr/lib64/firefox/distribution", "network.proxy.type" },
    { "/usr/bin/firefox", "/usr/lib/firefox/distribution", "Proxy" },
  }
  for i, place in ipairs(places) do
    local program, dir, key = place[1]!, place[2]!, place[3]!
    local root = tmp .. "/" .. tostring(i)
    assert(Fs.mkdirs(root .. dir))
    assert(Fs.write(root .. dir .. "/a.json", '{"HomepageLocation": "x"}'))
    assert(tailnet.policy_of(program, root) == nil, program)
    local file = root .. dir .. (if program:find("firefox") ~= nil then "/policies.json" else "/b.json" end)
    assert(Fs.write(file, '{"' .. key .. '": {}}'))
    assert(tailnet.policy_of(program, root) == file, program .. " " .. dir)
    assert(tailnet.policy_of("/usr/bin/other", root) == nil)
    assert(tailnet.policy_of("/usr/bin/x-" .. (if program:find("brave") ~= nil then "firefox" else "brave" end), root) == nil)
    -- A browser named by a link is held by its own policy.
    assert(Fs.symlink(program, root .. "/x-www-browser"))
    assert(tailnet.policy_of(root .. "/x-www-browser", root) == file, program)
  end
  -- A browser's name that leads to a program of another name.
  assert(Fs.mkdirs(tmp .. "/etc/brave/policies/managed"))
  assert(Fs.write(tmp .. "/etc/brave/policies/managed/a", '{"ProxyMode": "direct"}'))
  assert(Fs.symlink("wrapper", tmp .. "/brave-browser"))
  assert(tailnet.policy_of(tmp .. "/brave-browser", tmp) == tmp .. "/etc/brave/policies/managed/a")
  -- Firefox reads no other file of its directory.
  assert(Fs.mkdirs(tmp .. "/etc/firefox/policies"))
  assert(Fs.write(tmp .. "/etc/firefox/policies/policies.json.bak", '{"policies": {"Proxy": {}}}'))
  assert(tailnet.policy_of("/usr/bin/firefox", tmp) == nil)
  -- A Firefox of its own directory, by a link to it.
  assert(Fs.mkdirs(tmp .. "/opt/distribution"))
  assert(Fs.write(tmp .. "/opt/firefox", ""))
  assert(Fs.write(tmp .. "/opt/distribution/policies.json", '{"policies": {"Proxy": {}}}'))
  assert(Fs.symlink("opt/firefox", tmp .. "/firefox"))
  assert(Fs.symlink(tmp .. "/opt/firefox", tmp .. "/whole"))
  for _, link in ipairs({ "/firefox", "/whole" }) do
    assert(tailnet.policy_of(tmp .. link, tmp) == tmp .. "/opt/distribution/policies.json", link)
  end
  assert(tailnet.standard.policy(tmp .. "/firefox") == tmp .. "/opt/distribution/policies.json")
end

local function test_firefox_on_macos(tmp: string)
  local app = tmp .. "/Firefox.app"
  local held = app .. "/Contents/Resources/distribution"
  assert(Fs.mkdirs(held))
  assert(Fs.write(held .. "/policies.json", '{"policies": {"Proxy": {}}}'))
  for _, name in ipairs({ app, app .. "/", app .. "/Contents/MacOS/firefox" }) do
    assert(tailnet.standard.forced("org.mozilla.firefox", name) == held .. "/policies.json", name)
  end
  local _, plan = run({ "tailscale", "browse", "--browser", "Firefox" }, nil, { darwin = true })
  assert(plan ~= nil and plan.profile!:find("/firefox$") ~= nil, plan and plan.profile)
  assert(Fs.symlink(app .. "/Contents/MacOS/firefox", tmp .. "/browser"))
  for _, name in ipairs({ "Firefox", "Firefox Nightly", tmp .. "/browser" }) do
    local code = run({ "tailscale", "browse", "--browser", name }, nil,
      { darwin = true, forced = "/Library/Managed Preferences/org.mozilla.firefox.plist" })
    assert(code == bare.undone, name)
  end
end

--- Firefox is given its proxy in its profile, and its own flags.
local function test_firefox_is_opened()
  local root = assert(Fs.absolute(assert(Fs.mkdtemp("cosmic-tailnet-firefox-"))))
  assert(Fs.symlink("firefox", root .. "/x-www-browser"))
  assert(Fs.write(root .. "/firefox", "#!/bin/sh\nprintf '%s\\n' \"$@\" > '" .. root .. "/out'\n"))
  assert(Fs.chmod(root .. "/firefox", 448))
  local said: mut {string} = {}
  tailnet.show({ listen = Net.tcp("127.0.0.1", 1080), shown = "127.0.0.1:1080", hostname = "laptop", state = root,
    ephemeral = false, browser = { root .. "/x-www-browser" }, profile = root .. "/profile" }, "http://laptop/",
    function(line: string) said[#said + 1] = line end)
  assert(#said == 0, table.concat(said, "; "))
  assert(assert(Fs.read(root .. "/out", 4096)) == "--profile\n" .. root .. "/profile\nhttp://laptop/\n")
  local settings = assert(Fs.read(root .. "/profile/user.js", 4096))
  assert(settings:find('"network.proxy.type", 2)', 1, true) ~= nil and
      settings:find('"browser.fixup.dns_first_for_single_words", true)', 1, true) ~= nil, settings)
  assert(settings:find('"network.proxy.autoconfig_url", "http://127.0.0.1:1080/proxy.pac"', 1, true) ~= nil, settings)
  assert(Fs.remove_tree(root))
end

--- Each browser is held to its own policy, whatever the case or path it
--- is named by, and one with no known policy to none.
local function test_each_browser_has_its_own_policy()
  local chrome <const> = "/Library/Managed Preferences/com.google.Chrome.plist"
  for _, name in ipairs({ "google chrome", "/Applications/Google Chrome.app/" }) do
    local code = run({ "tailscale", "browse", "--browser", name }, nil, { darwin = true, forced = chrome })
    assert(code == bare.undone, name)
  end
  for _, name in ipairs({ "Chromium", "Vivaldi", "Arc", "/Users/edge/Chromium.app" }) do
    local code, _, said = run({ "tailscale", "browse", "--browser", name }, nil, { darwin = true, forced = chrome })
    assert(code == 0, name .. ": " .. said)
  end
  local code = run({ "tailscale", "browse", "--browser", "microsoft edge" }, nil,
    { darwin = true, forced = "/Library/Managed Preferences/com.microsoft.Edge.plist" })
  assert(code == bare.undone)
end

--- A plan whose browser is a shell running `script` with the browser's
--- flags as its arguments.
local function shell_plan(root: string, script: string, shown: string): tailnet.Plan
  return {
    listen = Net.tcp("127.0.0.1", 1080), shown = shown, hostname = "laptop", state = root, ephemeral = false,
    browser = { "/bin/sh", "-c", script, "sh" }, profile = root .. "/browser",
  }
end

local function test_the_browser_is_opened_and_its_failure_told()
  local root = assert(Fs.absolute(assert(Fs.mkdtemp("cosmic-tailnet-show-"))))
  local said: mut {string} = {}
  local err = function(line: string) said[#said + 1] = line end
  local out = root .. "/out"
  assert(Env.with("TS_AUTHKEY", "tskey-secret", function()
    tailnet.show(shell_plan(root, "{ printf '%s\\n' \"$@\"; env; } > '" .. out .. "'", "127.0.0.1:1080"), "http://laptop/", err)
  end))
  assert(#said == 0, table.concat(said, "; "))
  local text = assert(Fs.read(out, 1 << 20))
  assert(text:find("--proxy-pac-url=http://127.0.0.1:1080/proxy.pac\n--user-data-dir=" .. root .. "/browser\n", 1, true) == 1, text)
  assert(text:find("\nhttp://laptop/\n", 1, true) ~= nil and not text:find("tskey-secret", 1, true), text)
  assert((assert(Fs.stat(root .. "/browser")).mode & 0x1ff) == 448)
  tailnet.show(shell_plan(root, "exit 3", "127.0.0.1:1080"), "http://laptop/", err)
  assert(#said == 1 and said[1]!:find("exit 3", 1, true) ~= nil, table.concat(said, "; "))
  assert(Fs.remove_tree(root))
end

--- With an exit node no browser is given a way around the proxy.
local function test_a_browser_with_an_exit_node_goes_direct_nowhere()
  local root = assert(Fs.absolute(assert(Fs.mkdtemp("cosmic-tailnet-exit-"))))
  local said: mut {string} = {}
  local out = root .. "/out"
  tailnet.show({ ...shell_plan(root, "printf '%s\\n' \"$@\" > '" .. out .. "'", "127.0.0.1:1080"), exit_node = "home" },
    "http://laptop/", function(line: string) said[#said + 1] = line end)
  assert(#said == 0, table.concat(said, "; "))
  local text = assert(Fs.read(out, 1 << 20))
  assert(text:find("--proxy-server=http://127.0.0.1:1080\n", 1, true) == 1 and not text:find("pac", 1, true), text)
  assert(text:find("disable_non_proxied_udp", 1, true) ~= nil, text)
  local prefs = tailnet.firefox_settings("[::1]:1080", true)
  assert(prefs:find('"network.proxy.ssl", "::1"', 1, true) ~= nil and not prefs:find("autoconfig", 1, true), prefs)
  assert(prefs:find('"network.proxy.failover_direct", false', 1, true) ~= nil, prefs)
  assert(Fs.remove_tree(root))
end

--- A proxy that serves the address already may have no exit node.
local function test_browse_with_an_exit_node_opens_no_other_proxy()
  local root = assert(Fs.absolute(assert(Fs.mkdtemp("cosmic-tailnet-other-"))))
  local said: mut {string} = {}
  Net.with_loopback(function(conn: Net.Conn)
    NetProxy.serve(conn, { dial = function(_: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
      return nil, Failure.new("none")
    end, pac = function(): string return Proxy.pac("127.0.0.1:1", "") end })
  end, function(port: integer)
    local plan = { ...shell_plan(root, "touch '" .. root .. "/opened'", "127.0.0.1:" .. tostring(port)),
      listen = Net.tcp("127.0.0.1", port), exit_node = "home" }
    assert(tailnet.standard.serve(plan, function(line: string) said[#said + 1] = line end) == bare.undone)
  end)
  assert(said[#said]!:find("may not go through the exit node home", 1, true) ~= nil, table.concat(said, "; "))
  assert(Fs.stat(root .. "/opened") == nil)
  assert(Fs.remove_tree(root))
end

--- The proxy's stop cancels the task the browser is waited for in: the
--- browser ends, and that is no failure to tell.
local function test_a_cancelled_browser_is_ended()
  local root = assert(Fs.mkdtemp("cosmic-tailnet-stop-"))
  local said: mut {string} = {}
  local pid_file = root .. "/pid"
  Poll.run(function()
    local task = Poll.spawn(function()
      tailnet.show(shell_plan(root, "echo $$ > '" .. pid_file .. ".new'; mv '" .. pid_file .. ".new' '" .. pid_file ..
          "'; exec sleep 60", "127.0.0.1:1080"), "http://laptop/", function(line: string)
            said[#said + 1] = line
          end)
    end)
    local deadline = Clock.monotonic_ns() + Clock.seconds(8)
    while Fs.stat(pid_file) == nil do
      assert(Clock.monotonic_ns() < deadline, "the browser did not start: " .. table.concat(said, "; "))
      assert(Clock.sleep(Clock.ms(10)))
    end
    task:cancel()
    assert(task:join(Clock.seconds(8)))
  end)
  assert(#said == 0, table.concat(said, "; "))
  local pid = math.tointeger(tonumber((assert(Fs.read(pid_file, 64)):gsub("%s", ""))))!
  assert(Proc.gone(pid) == true, "the browser outlived the stop")
  assert(Fs.remove_tree(root))
end

local function test_a_proxy_already_serving_is_known_by_its_pac_file()
  local function serving(body: string): boolean
    local known = false
    Net.with_loopback(function(conn: Net.Conn)
      local _, _ = conn:read()
      local _, _ = conn:write(("HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"):format(#body, body))
    end, function(port: integer)
      known = tailnet.serves(shell_plan("/nowhere", "exit 0", "127.0.0.1:" .. tostring(port)))
    end)
    return known
  end
  assert(serving(Proxy.pac("127.0.0.1:1080", "example.ts.net")))
  assert(not serving("some other server"))
end

local function test_the_kept_password()
  local root = assert(Fs.mkdtemp("cosmic-tailnet-secret-"))
  local path = root .. "/state/proxy-password"
  local secret = assert(tailnet.standard.secret)
  local made, why = secret(path)
  assert(made ~= nil and made:find("^" .. ("%x"):rep(48) .. "\n$") ~= nil, why)
  assert((assert(Fs.stat(path)).mode & 0x1ff) == 384)
  assert((assert(Fs.stat(root .. "/state")).mode & 0x1ff) == 448)
  local again, _ = secret(path)
  assert(again == made, "a second run keeps the first's")
  assert(Fs.chmod(path, 420))
  local open, why2 = secret(path)
  assert(open == nil and why2:find("chmod 600", 1, true) ~= nil, why2)
  assert(Fs.remove_tree(root))
end

local function test_a_policy_that_sets_the_proxy()
  local root = assert(Fs.mkdtemp("cosmic-tailnet-policy-"))
  assert(Fs.write(root .. "/com.google.Chrome.plist", "bplist00 ... ProxyMode fixed_servers"))
  assert(Fs.write(root .. "/com.brave.Browser.plist", "bplist00 ... HomepageLocation"))
  assert(tailnet.forced_in({ root .. "/nowhere", root }, "com.google.Chrome") == root .. "/com.google.Chrome.plist")
  assert(tailnet.forced_in({ root }, "com.brave.Browser") == nil)
  assert(tailnet.forced_in({ root }, "com.microsoft.Edge") == nil)
  assert(Fs.write(root .. "/org.mozilla.firefox.plist", "bplist00 ... Proxy Mode"))
  assert(tailnet.forced_in({ root }, "org.mozilla.firefox") == root .. "/org.mozilla.firefox.plist")
  assert(Fs.remove_tree(root))
end
