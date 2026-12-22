--- `cosmic tailscale proxy` (cmd/cosmic/tailnet.tl)'s command line, with
--- the node and server stood in for: what a line asks for, and what it
--- refuses before a node starts.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Proxy = require("cosmic.tailnet.proxy")
local tailnet = require("cmd.cosmic.tailnet")
local bare = require("internal.build.bare")
local type shared = require("cmd.cosmic.tailnet_run")
local Help = require("cmd.cosmic.help.tailscale")
local verb_spec = require("cmd.cosmic.verb_spec")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" }, profiles = { "system" } }

--- The machine a run stands in: macOS or not, the file of Chrome's
--- policy that sets a proxy, the programs on PATH, and the passwords kept.
local record Host
  darwin?: boolean
  forced?: string
  programs?: {string}
  secrets?: mut {string: string}
  last?: string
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
    launch = function(node: shared.Node, words: {string}, _: function(line: string)): integer
      local line = "launch " .. node.hostname .. " " .. table.concat(words, "|")
      said[#said + 1] = line
      return 7
    end,
    join = function(state: string, to: string, port: integer, _: function(line: string)): integer
      local line = ("join %s %s %d"):format(state, to, port)
      said[#said + 1] = line
      return bare.ok
    end,
    forward = function(node: shared.Node, routes: {shared.Route}, _: function(line: string)): integer
      local line = "forward " .. node.hostname
      for _, r in ipairs(routes) do
        line = line .. (" %d=%s %d"):format(r.at, r.host, r.port)
      end
      said[#said + 1] = line
      return bare.ok
    end,
    serve = function(plan: tailnet.Plan, _: function(line: string)): integer
      served = plan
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
    darwin = function(): boolean return h.darwin == true end,
    forced = function(domain: string): string?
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

local function test_defaults()
  local code, plan, said = run({ "tailscale", "proxy" })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "127.0.0.1:1080" and plan.listen.host == "127.0.0.1" and plan.listen.port == 1080)
  assert(plan.hostname == "cosmic-proxy" and plan.password == nil and not plan.ephemeral)
  assert(plan.state == "/home/u/.local/share/cosmic/tailnet/cosmic-proxy", plan.state)
end

local function test_options()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "[::1]:8080", "--hostname", "work-laptop",
    "--ephemeral", "--control-url", "https://hs.example" })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "[::1]:8080" and plan.hostname == "work-laptop" and plan.ephemeral and plan.state == nil)
  assert(plan.control_url == "https://hs.example")
end

local function test_off_loopback_needs_a_password()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080" })
  assert(code == bare.refused and plan == nil and said:find("give --password-file", 1, true) ~= nil, said)
  local code2, plan2, said2 = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080", "--password-file", "pw" },
    { pw = "sesame\n" })
  assert(code2 == 0 and plan2 ~= nil and plan2.password == "sesame", said2)
  local code3, _, said3 = run({ "tailscale", "proxy", "--password-file", "pw" }, { pw = "\n" })
  assert(code3 == bare.refused and said3:find("1 to 255 bytes", 1, true) ~= nil, said3)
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
  assert(text:find("--user-data-dir=" .. root .. "/browser\n--proxy-pac-url=http://127.0.0.1:1080/proxy.pac\n", 1, true) == 1, text)
  assert(text:find("\nhttp://laptop/\n", 1, true) ~= nil and not text:find("tskey-secret", 1, true), text)
  assert(assert(Fs.stat(root .. "/browser")).mode & 0x1ff == 448)
  tailnet.show(shell_plan(root, "exit 3", "127.0.0.1:1080"), "http://laptop/", err)
  assert(#said == 1 and said[1]!:find("exit 3", 1, true) ~= nil, table.concat(said, "; "))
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
  assert(Proc.gone(pid), "the browser outlived the stop")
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
  assert(assert(Fs.stat(path)).mode & 0x1ff == 384)
  assert(assert(Fs.stat(root .. "/state")).mode & 0x1ff == 448)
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
  assert(Fs.remove_tree(root))
end
