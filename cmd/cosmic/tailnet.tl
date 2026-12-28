--- `cosmic tailscale proxy` runs a tailnet node in this process ([`cosmic.tailnet`]) and a proxy into it
--- ([`cosmic.tailnet.proxy`]), for a machine where Tailscale is not installed. `cosmic tailscale browse` serves the
--- same proxy and opens a browser with its own profile using it. `run` gives a program the proxy's environment
--- variables, `connect` pipes to one port, `forward` forwards a loopback port to a tailnet port, and `exec` runs a
--- program on a node where `machine` serves ([`cmd.cosmic.tailnet_run`]). The help page
--- ([`cmd.cosmic.help.tailscale`]) describes each command. [`cmd/cosmic/tailscale.tl`] loads this module only for
--- those commands; the other commands talk to the machine's own node.
---
--- The command line is checked before the node starts. `--listen` must be a numeric `host:port` (`[::1]:1080` for
--- IPv6). A listen address off the loopback requires `--password-file`, whose first line (without its trailing
--- newline) must be 1 to 255 bytes. `--ephemeral` keeps no `--state`. By default, state lives in
--- `$XDG_DATA_HOME/cosmic/tailnet/<hostname>` (`~/.local/share/...`) on both macOS and Linux.
---
--- Exit codes:
--- - 0: stopped by signal (SIGINT, SIGTERM).
--- - 2: invalid command line.
--- - 5: the node could not join, a tunnel did not come up, a port could not be listened on, or a password file or
---   WireGuard config could not be read, held nothing, or was readable by group or others. For `browse`, also no
---   browser found or a managed policy that sets the browser's proxy.
---
--- Errors go to standard error as `cosmic: tailscale: ...`.

local Verb = require("cmd.cosmic.help.tailscale")
local type Failure = require("cosmic.failure")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Key = require("cosmic.key")
local TailKey = require("cosmic.tailnet.key")
local NetProxy = require("cosmic.net.proxy")
local Proxy = require("cosmic.tailnet.proxy")
local Router = require("cosmic.net.router")
local ProxyLine = require("cmd.cosmic.proxy_line")
local Rand = require("cosmic.rand")
local TerminalText = require("cosmic.terminal_text")
local Wireguard = require("cosmic.wireguard")
local bare = require("internal.build.bare")
local shared = require("cmd.cosmic.tailnet_run")
local sys = require("cosmic.sys")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The commands of `cosmic tailscale` that join a tailnet: `run` is what
--- [`cmd/cosmic/tailscale.tl`] calls.
local record verb
  --- What a checked command line asks for.
  record Plan
    --- Where the proxy listens.
    listen: Net.Address
    --- `listen` as `host:port`, for the PAC file and the log.
    shown: string
    hostname: string
    --- The state's directory; nil for an ephemeral node.
    state?: string
    ephemeral: boolean
    --- Whether the hostname was given with its default state, so a later command can reuse it once the node has
    --- joined.
    kept?: boolean
    password?: string
    control_url?: string
    control_key?: Key.Public
    --- The exit node the proxy routes public hosts through, or nil if none.
    exit_node?: string
    --- For `proxy`: the WireGuard tunnel config that the proxy also uses, or nil if none.
    wireguard?: Wireguard.Config
    --- For `browse`: the browser's command line up to its own flags
    --- (`open -na "Google Chrome" --args` on macOS); nil for `proxy`.
    browser?: {string}
    --- For `browse`: the browser's own profile, in the state.
    profile?: string
  end
  --- What `run` reads and runs; tests replace this.
  record Io
    --- Writes an error line, without a trailing newline.
    err: function(line: string)
    --- Reads a file whole ([`Fs.read`]); refuses files readable by their group or others.
    read: function(path: string): string?, string
    --- Returns the default state's base directory ([`Fs.data_dir`] of `cosmic`), without creating it.
    data_dir: function(): string?, string
    --- Returns the last hostname given to a command whose node joined, or nil if none.
    last: function(): string?
    --- Runs a program for `run` ([`shared.run`]) and returns its exit status.
    launch: function(node: shared.Node, argv: {string}, err: function(line: string)): integer
    --- Joins standard input and output to a port for `connect` ([`shared.connect`]) and returns the exit code.
    join: function(state: string?, host: string, port: integer, err: function(line: string)): integer
    --- Returns true if this process is inside a `run` ([`shared.inside`]).
    inside: function(): boolean
    --- Returns true if the environment names a proxy on this machine that reaches `host` ([`shared.proxied`]).
    proxied: function(host: string): boolean
    --- Forwards loopback ports to tailnet ports for `forward` ([`shared.forward`]) and returns the exit code.
    forward: function(node: shared.Node, routes: {shared.Route}, err: function(line: string)): integer
    --- Runs the cosmic program `words` on the machine at `port` of `host` ([`shared.exec`]) and returns its exit
    --- status.
    exec: function(node: shared.Node?, host: string, port: integer, words: {string}, err: function(line: string)): integer
    --- Serves this machine at `port` of the node until it stops and returns the exit code.
    machine: function(node: shared.Node, port: integer, err: function(line: string)): integer
    --- Runs `plan` until it stops, writing any failure reason to `err`, and returns the exit code.
    serve: function(plan: verb.Plan, err: function(line: string)): integer
    --- Returns the password kept at `path` for `browse`, creating a random one (mode 600) if none exists.
    secret: function(path: string): string?, string
    --- Returns the path to program `name` ([`Proc.find`]), or nil if not found.
    find: function(name: string): string?
    --- Returns the directory where a snap browser may keep files (`~/snap/chromium/common`) for the browser at
    --- `path`, or nil if it is not a snap browser.
    snap: function(path: string): string?
    --- Returns true on macOS.
    darwin: function(): boolean
    --- Returns the managed policy file that sets a proxy (which browser flags cannot override) for `domain`
    --- (`com.google.Chrome`), or nil if none does.
    forced: function(domain: string, app: string): string?
    --- Returns the managed policy file that sets a proxy on Linux for the browser at `path`, or nil if none does.
    policy: function(path: string): string?
  end
  --- The process's own [`Io`].
  standard: Io
end

--- Maximum clients served at once. Each holds a descriptor, and macOS gives a process 256 by default. An extra client
--- waits for one to close.
local CONNECTIONS <const> = 128

--- The status of a program that is not there, as a shell gives it.
local NOT_FOUND <const> = 127

--- macOS's program that opens an app.
local OPEN <const> = "/usr/bin/open"

--- Browsers searched for on Linux, in order. Chromium-based browsers come first because they take all profile
--- settings as flags.
local LINUX <const>: {string} = {
  "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "brave-browser", "brave", "microsoft-edge",
  "microsoft-edge-stable", "vivaldi", "vivaldi-stable", "firefox",
}

--- Managed policy directories for Linux browsers, matched by a word in the program name (`microsoft-edge-stable`,
--- `chrome`). Ubuntu builds Chromium to read an extra directory of its own.
local POLICIES <const>: {{string}} = {
  { "chrome", "/etc/opt/chrome/policies/managed" },
  { "chromium", "/etc/chromium/policies/managed", "/etc/chromium-browser/policies/managed" },
  { "brave", "/etc/brave/policies/managed" },
  { "edge", "/etc/opt/edge/policies/managed" },
  { "vivaldi", "/etc/vivaldi/policies/managed", "/etc/chromium/policies/managed" },
  { "firefox", "/etc/firefox/policies", "/usr/lib/firefox/distribution", "/usr/lib64/firefox/distribution" },
}

--- The preference domain that holds each browser's managed policy on
--- macOS, by its app's name in lower case.
local DOMAINS: {string: string} = {
  ["google chrome"] = "com.google.Chrome",
  chromium = "org.chromium.Chromium",
  ["brave browser"] = "com.brave.Browser",
  ["microsoft edge"] = "com.microsoft.Edge",
  vivaldi = "com.vivaldi.Vivaldi",
  firefox = "org.mozilla.firefox",
}

--- What is said of a policy file that sets a browser's proxy.
local FORCED <const> = " sets the browser's proxy, which `browse` cannot override: give --browser another browser"

--- Refuses the command line on `complain`, writing the reason followed by the usage line.
local function refuse(complain: function(line: string), why: string, sub: string): integer
  return Flags.refuser(Verb, "cosmic tailscale", complain)(why, sub)
end

--- Resolves symlinks in `path`, or returns `path` if it is not a link. Does not follow a snap's link, because snap
--- binaries link to snapd, which tells them apart by the link's name.
local function linked(path: string): string
  local at = path
  for _ = 1, 16 do
    if at:find("/snap/bin/", 1, true) ~= nil then return at end
    local to, _ = Fs.readlink(at)
    if to == nil then return at end
    at = if to:sub(1, 1) == "/" then to else Fs.dirname(at) .. "/" .. to end
  end
  return at
end

--- Returns the browser's lower-case name from the end of its program or app path.
local function called(path: string): string
  return (path:gsub("/+$", ""):match("[^/]*$")!:lower():gsub("%.app$", ""))
end

--- Returns true if the browser in `argv` is Firefox, which takes its own flags. A program may be named by a link
--- (`x-www-browser`).
local function is_firefox(argv: {string}): boolean
  local path = if argv[1] == OPEN then argv[3]! else argv[1]! end
  return called(path):find("^firefox") ~= nil or called(linked(path)):find("^firefox") ~= nil
end

--- Private address ranges that a browser reaches directly (along with this machine) when an exit node carries the
--- rest.
local PRIVATE <const> = { "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16" }

--- Returns the `user.js` for Firefox's profile: the proxy's PAC file at `shown`, short names (`hub`) opened instead
--- of searched, and no welcome page. With an exit node (`out`), it configures the proxy directly so traffic does not
--- bypass it on failure.
function verb.firefox_settings(shown: string, out: boolean): string
  local proxy = ('user_pref("network.proxy.type", 2);\nuser_pref("network.proxy.autoconfig_url", %q);'):format(
    "http://" .. shown .. "/proxy.pac")
  if out then
    local host, port = shown:match("^%[?(.-)%]?:(%d+)$")
    local lines: mut {string} = { 'user_pref("network.proxy.type", 1);' }
    for _, kind in ipairs({ "http", "ssl" }) do
      lines[#lines + 1] = ('user_pref("network.proxy.%s", %q);'):format(kind, host or "")
      lines[#lines + 1] = ('user_pref("network.proxy.%s_port", %s);'):format(kind, port or "0")
    end
    lines[#lines + 1] = ('user_pref("network.proxy.no_proxies_on", %q);'):format("localhost, .localhost, .local, 127.0.0.0/8, " ..
        table.concat(PRIVATE, ", "))
    lines[#lines + 1] = 'user_pref("network.proxy.failover_direct", false);'
    lines[#lines + 1] = 'user_pref("network.proxy.allow_bypass", false);'
    lines[#lines + 1] = 'user_pref("media.peerconnection.ice.proxy_only", true);'
    proxy = table.concat(lines, "\n")
  end
  return table.concat({
    proxy,
    'user_pref("browser.fixup.dns_first_for_single_words", true);',
    'user_pref("browser.shell.checkDefaultBrowser", false);',
    'user_pref("browser.aboutwelcome.enabled", false);',
    'user_pref("browser.startup.homepage_override.mstone", "ignore");',
    'user_pref("datareporting.policy.dataSubmissionPolicyBypassNotification", true);',
    "",
  }, "\n")
end

--- Returns the directory where the browser at `path` may keep files if it is a snap (`<home>/snap/chromium/common`),
--- or nil otherwise. Matches either a snapd binary (/snap/bin/chromium) or a wrapper script that runs one, such as
--- Ubuntu's /usr/bin/chromium-browser.
function verb.snap_of(path: string, home: string): string?
  local program = linked(path)
  local name = program:match("/snap/bin/([%w_-]+)[^/]*$")
  if name == nil then
    local text, _ = Fs.read(program, 1 << 16)
    if text ~= nil and text:sub(1, 2) == "#!" then
      -- Strip comments so a comment naming a snap does not match.
      name = text:gsub("\n%s*#[^\n]*", ""):match("/snap/bin/([%w_-]+)")
    end
  end
  if name == nil then return nil end
  return home .. "/snap/" .. name .. "/common"
end

--- Opens `url` in `plan`'s browser using the proxy's PAC file, and waits for the launcher to exit: immediately for
--- macOS `open`, or when the browser exits if run directly. Writes the reason to `err` if it cannot start or fails.
--- If the task is cancelled, it stops the program and returns.
function verb.show(plan: verb.Plan, url: string, err: function(line: string))
  -- A browser that is already open keeps the proxy settings it was started with.
  local profile = assert(plan.profile) .. (if plan.exit_node ~= nil then "-exit" else "" end)
  local made, made_why = Fs.mkdirs(profile, 448)
  -- An app started by `open` runs in `/`, not the current directory, so the profile path must be absolute.
  local whole, whole_why = Fs.absolute(profile)
  if whole == nil then
    err("cosmic: tailscale: the browser's profile: " .. tostring(if made == nil then made_why else whole_why end))
    return
  end
  local argv: mut {string} = { table.unpack(assert(plan.browser)) }
  local out = plan.exit_node ~= nil
  local flags: {string}
  if is_firefox(argv) then
    -- Firefox takes its proxy settings from its profile alone.
    local wrote, unwritten = Fs.write(whole .. "/user.js", verb.firefox_settings(plan.shown, out))
    if wrote == nil then
      err("cosmic: tailscale: the browser's profile: " .. tostring(unwritten))
      return
    end
    -- No `--new-instance`: a Firefox that has the profile open opens `url`.
    flags = { "--profile", whole, url }
  else
    -- A PAC file that cannot be fetched falls back to direct connections, and WebRTC bypasses a proxy. Avoid both
    -- when using an exit node.
    local ways = if out then "--proxy-server=http://" .. plan.shown else "--proxy-pac-url=http://" .. plan.shown .. "/proxy.pac" end
    local given: mut {string} = { ways, "--user-data-dir=" .. whole, "--no-first-run", "--no-default-browser-check" }
    if out then
      given[#given + 1] = "--proxy-bypass-list=*.local;" .. table.concat(PRIVATE, ";")
      given[#given + 1] = "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"
    end
    given[#given + 1] = url
    flags = given
  end
  for _, flag in ipairs(flags) do
    argv[#argv + 1] = flag
  end
  -- Do not pass the node's auth key to the browser.
  local env = Env.all()
  env["TS_AUTHKEY"] = nil
  env["TS_AUTH_KEY"] = nil
  -- `open` writes launch errors to stderr; a browser's own stderr is noise.
  local started, why = Child.start(argv, {
    timeout_ns = Child.FOREVER, env = env, stdin = "null", stdout = "null",
    stderr = if argv[1] == OPEN then nil else "null" end,
  })
  if started == nil then
    err("cosmic: tailscale: could not open the browser: " .. tostring(why))
    return
  end
  local child <close> = started
  local result, _ = child:wait()
  if result ~= nil and not result.ok then
    local how = if result.code ~= nil then "exit " .. tostring(result.code) else "signal " .. tostring(result.signal) end
    err("cosmic: tailscale: the browser did not open, or failed (" .. how .. ")")
  end
end

--- Returns whether a proxy already serves `plan`'s address by checking for its PAC file.
function verb.serves(plan: verb.Plan): boolean
  local got, _ = Http.get("http://" .. plan.shown .. "/proxy.pac", { timeout_ns = Clock.seconds(3) })
  return got ~= nil and got.status == 200 and got.body:find("FindProxyForURL", 1, true) ~= nil
end

--- Returns the acceptors for a node's process: `listener`, plus the node's socket in `state` (pass nil if other
--- commands cannot share the node). If another process already holds the node, closes `listener`, writes the error to
--- `err`, and returns nil.
function verb.doors(state: string?, listener: Net.Acceptor, err: function(line: string)): {Net.Acceptor}?
  if state == nil then return { listener } end
  local socket, why = shared.listen(state)
  if socket ~= nil then return { listener, socket } end
  if shared.taken(why) then
    local _, _ = listener:close()
    err("cosmic: tailscale: another `cosmic tailscale` command runs this node: stop it first, or give another --hostname")
    return nil
  end
  err("cosmic: tailscale: other commands cannot share this node: " .. tostring(why))
  return { listener }
end

--- Serves a proxy client. A client on the node's own socket (owned by the same user) needs no password and dials with
--- `own`, or `opts.dial` if `own` is nil.
function verb.answer(conn: Net.Conn, opts: NetProxy.Options, own?: NetProxy.Dial)
  if shared.is_own(conn) then
    -- The client is told why a dial fails, so do not log it.
    NetProxy.serve(conn, { dial = own or opts.dial, stats = opts.stats, timeouts = { idle_ns = shared.idle_ns } })
  else
    NetProxy.serve(conn, opts)
  end
end

--- Joins the tailnet and serves the proxy until a signal stops it.
local function serve(plan: verb.Plan, err: function(line: string)): integer
  local say = shared.sayer(err)
  local node = shared.node({
    hostname = plan.hostname, state = plan.state, ephemeral = plan.ephemeral, control_url = plan.control_url,
    control_key = plan.control_key, exit_node = plan.exit_node,
  }, err)
  local out = plan.exit_node ~= nil
  local config = plan.wireguard
  local tunnel: Wireguard.Tunnel? = nil
  -- Whether the tunnel is for public hosts too.
  local whole = false
  local networks: mut {Router.Network} = { Router.tailnet{ node = node, exit = out } }
  if config ~= nil then
    local made, bad = Wireguard.new(config, { log = say })
    if made == nil then
      node:close()
      say(tostring(bad))
      return bare.undone
    end
    tunnel = made
    local network = Router.wireguard{ config = config, tunnel = made }
    whole = network:carries_rest()
    networks[#networks + 1] = network
  end
  --- Ends what the proxy goes through.
  local function close()
    if tunnel ~= nil then tunnel:close() end
    node:close()
  end
  local password = plan.password
  local pac = function(): string
    return if out or whole then Proxy.pac_all(plan.shown, config) else Proxy.pac(plan.shown, node:suffix(), config) end
  end
  local dial = Router.new(networks):dialer()
  -- A `run` that shares the node may outlive this proxy and start its own node. Its traffic would then bypass the
  -- tunnel, so do not give it the tunnel from the start.
  local tailnet = Router.new({ networks[1]! }):dialer()
  local stats: NetProxy.Stats = { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  -- A peer's name is its owner's to choose, and `curl` may show it to a terminal.
  local function shown(page: string): string
    return bare.escape(page, { strict_utf8 = true, keep_tab_newline = true })
  end
  local status = function(): string return shown(Proxy.report(node, stats)) end
  local home = function(): string return shown(Proxy.home(node, stats)) end
  local own = function(host: string): boolean return Proxy.own(node, host) end
  -- Listen before bringing the node up, so a port in use fails before sign-in.
  local listener, refused = Net.listen(plan.listen)
  if listener == nil then
    close()
    if plan.browser ~= nil and verb.serves(plan) then
      if out then
        err("cosmic: tailscale: a proxy already serves at " .. plan.shown ..
            ", which may not go through the exit node " .. plan.exit_node! .. ": stop it first, or give another --listen")
        return bare.undone
      end
      err("cosmic: tailscale: a proxy already serves at " .. plan.shown .. ": opening the browser to it (its password is the one it was started with)")
      verb.show(plan, "http://" .. plan.hostname:lower() .. "/", err)
      return bare.ok
    end
    err("cosmic: tailscale: " .. tostring(refused))
    return bare.undone
  end
  local listening = verb.doors(plan.state, listener, err)
  if listening == nil then
    close()
    return bare.undone
  end
  local browser: Poll.Task? = nil
  local ok, why = Net.serve{
    listeners = {},
    listening = listening,
    limits = { connections = CONNECTIONS },
    on_start = function(): (true) | (nil, Failure)
      -- Bring the tunnel up before the node, which may wait for a sign-in.
      if tunnel ~= nil then
        local risen, why = tunnel:up()
        if risen == nil then return nil, why end
      end
      local up, lost = node:up()
      -- The tunnel would otherwise keep the program from exiting.
      if up == nil then
        close()
        return nil, lost
      end
      return true
    end,
    on_end = function()
      local task = browser
      if task ~= nil then task:cancel() end
      close()
    end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      local pac_line = "; PAC file at http://" .. plan.shown .. "/proxy.pac, status at http://" .. plan.shown ..
        "/status"
      -- Whoever reaches the port acts as the node.
      local open_line = if password == nil then "; any program on this machine may use it" else "" end
      err(("cosmic: tailscale: %s is on the tailnet as %s; proxy (HTTP CONNECT, SOCKS5) at %s%s%s"):format(
        plan.hostname, table.concat(node:addresses(), " "), plan.shown, pac_line, open_line))
      if plan.exit_node ~= nil then
        local found, unfound = node:exit_node()
        err("cosmic: tailscale: " .. (if found ~= nil then "public hosts go through the exit node " .. plan.exit_node .. ", which sees each one"
          else "public hosts are out of reach until this is fixed: " .. bare.escape(unfound.message, { strict_utf8 = true }) end))
      end
      if config ~= nil then
        say("the WireGuard tunnel is up as " .. table.concat(config.addresses, " ") ..
            (if whole then ": public hosts go through it" else "" end))
      end
      if plan.kept == true then shared.remember(plan.hostname) end
      if plan.browser ~= nil then
        local url = "http://" .. Proxy.own_name(node, plan.hostname) .. "/"
        browser = Poll.spawn(function() verb.show(plan, url, err) end)
      end
    end,
    serve = function(conn: Net.Conn)
      verb.answer(conn, {
        dial = dial, password = password, pac = pac, status = status, home = home, own = own,
        stats = stats, log = say,
      }, tailnet)
    end,
    grace_ns = 0,
    -- A failure's stack is many lines.
    on_error = function(trouble: string)
      err("cosmic: tailscale: " .. bare.escape(trouble, { strict_utf8 = true, keep_tab_newline = true }))
    end,
  }
  if ok == nil then
    say(tostring(why))
    return bare.undone
  end
  return bare.ok
end

--- The time a refused client has to read the refusal.
local REFUSED_NS <const> = Clock.seconds(5)

--- Returns the reason the peer of `conn` (a connection on `node`) may not run programs here, or nil if the tailnet's
--- policy grants the peer [`Machine.CAPABILITY`] at the address it reached.
local function refusal(node: Router.Node, conn: Net.Conn): string?
  local peer, nobody = conn:peer()
  if peer == nil then return tostring(nobody) end
  local at, nowhere = conn:address()
  if at == nil then return tostring(nowhere) end
  local who, unknown = node:whois(assert(peer.host), at.host)
  if who == nil then return tostring(unknown) end
  if who == false then return "no node of the tailnet has the address " .. peer.host! end
  if who.caps[Machine.CAPABILITY] ~= nil then return nil end
  return ("the tailnet's policy does not grant %s to %s (%s) here"):format(Machine.CAPABILITY, who.node.name, who.user.login_name)
end

--- Serves this machine to the peer of `conn` if the policy allows it. Otherwise, reports the refusal reason to the
--- peer and to `say`.
function verb.admit(node: Router.Node, conn: Net.Conn, say: function(line: string))
  local why = refusal(node, conn)
  if why == nil then
    -- A lost connection has ended its programs and has no peer to notify.
    local _, _ = Machine.serve(conn, conn)
    return
  end
  say("refused: " .. why)
  local deadline = Clock.monotonic_ns() + REFUSED_NS
  conn:set_timeout(REFUSED_NS)
  local event: Machine.Event = { id = "", error = why }
  if conn:write(assert(Json.encode_any(event)) .. "\n") == nil then return end
  -- A close with requests unread could lose what was written.
  while true do
    local left = deadline - Clock.monotonic_ns()
    if left <= 0 then return end
    conn:set_timeout(left)
    local more = conn:read()
    if more == nil or more == false then return end
  end
end

--- Joins the tailnet and serves this machine on `port`, calling [`verb.admit`] for each connection until a signal
--- arrives. Any peer that the tailnet's policy permits runs programs here as this user. Other commands share the node
--- through its socket, as they share a proxy's node.
local function machine(of: shared.Node, port: integer, err: function(line: string)): integer
  local say = shared.sayer(err)
  local node = shared.node(of, err)
  -- The node has read these variables; do not expose them to child programs.
  for _, name in ipairs({ "TS_AUTHKEY", "TS_AUTH_KEY" }) do
    local _, _ = Env.set(name, nil)
  end
  local listening = verb.doors(of.state, assert(node:listen(port)), err)
  if listening == nil then
    node:close()
    return bare.undone
  end
  local dial = Router.new({ Router.tailnet{ node = node } }):dialer()
  local ok, why = Net.serve{
    listeners = {},
    listening = listening,
    on_start = function(): (true) | (nil, Failure)
      local up, lost = node:up()
      if up == nil then
        node:close()
        return nil, lost
      end
      return true
    end,
    on_end = function() node:close() end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      if of.kept == true then shared.remember(of.hostname) end
      say(("%s is on the tailnet as %s; whoever its policy grants %s runs programs here, by port %d"):format(
        of.hostname, table.concat(node:addresses(), " "), Machine.CAPABILITY, port))
    end,
    serve = function(conn: Net.Conn)
      if shared.is_own(conn) then
        NetProxy.serve(conn, { dial = dial, timeouts = { idle_ns = shared.idle_ns } })
      else
        verb.admit(node, conn, say)
      end
    end,
    -- The signal that stops the server ends the running programs too. Each wait for a program reads the server's
    -- guard.
    grace_ns = 0,
    on_error = function(trouble: string)
      err("cosmic: tailscale: " .. bare.escape(trouble, { strict_utf8 = true, keep_tab_newline = true }))
    end,
  }
  if ok == nil then
    say(tostring(why))
    return bare.undone
  end
  return bare.ok
end

--- Returns whether the policy file at `path` sets a proxy: Chromium's (`ProxyMode`, `ProxyServer`, `ProxyPacUrl`,
--- `ProxySettings`), Firefox's `Proxy`, or a Firefox preference (`network.proxy.type`).
local function sets_proxy(path: string): boolean
  local text, _ = Fs.read(path, 1 << 20)
  if text == nil then return false end
  for _, key in ipairs({ "ProxyMode", "ProxyServer", "ProxyPacUrl", "ProxySettings", '"Proxy"', "network.proxy." }) do
    if text:find(key, 1, true) ~= nil then return true end
  end
  return path:find("org.mozilla.", 1, true) ~= nil and text:find("Proxy", 1, true) ~= nil
end

--- Returns the managed-policy file in `dirs` that sets a proxy for preference domain `domain` (`com.google.Chrome`),
--- or nil if none does. A policy set from Google's cloud console has no such file.
function verb.forced_in(dirs: {string}, domain: string): string?
  for _, dir in ipairs(dirs) do
    local path = dir .. "/" .. domain .. ".plist"
    if sets_proxy(path) then return path end
  end
  return nil
end

--- Returns the managed-policy file under `root` ("" for this machine) that sets a proxy for the browser at `path` on
--- Linux, or nil if none does.
function verb.policy_of(path: string, root: string): string?
  local program = linked(path)
  local own = called(path) .. " " .. called(program)
  for _, entry in ipairs(POLICIES) do
    if own:find(entry[1]!, 1, true) ~= nil then
      local dirs: mut {string} = { table.unpack(entry, 2) }
      if entry[1] == "firefox" then
        dirs[#dirs + 1] = Fs.dirname(program) .. "/distribution"
      end
      for _, dir in ipairs(dirs) do
        if dir:sub(1, 1) == "/" and dir:find(root, 1, true) ~= 1 then dir = root .. dir end
        local names, _ = Fs.list(dir)
        for _, name in ipairs(names or {}) do
          local file = dir .. "/" .. name
          -- Chromium reads every file there; Firefox reads only `policies.json`.
          if (entry[1] ~= "firefox" or name == "policies.json") and sets_proxy(file) then
            return file
          end
        end
      end
    end
  end
  return nil
end

local standard: verb.Io = {
  err = bare.err,
  read = ProxyLine.secret,
  data_dir = function(): string?, string
    local dir, why = Fs.data_dir("cosmic", { make = false })
    if dir == nil then return nil, tostring(why) end
    return dir, ""
  end,
  serve = serve,
  secret = function(path: string): string?, string
    if Fs.stat(path) == nil then
      local bytes, why = Rand.entropy(24)
      if bytes == nil then return nil, tostring(why) end
      local made, why2 = Fs.mkdirs(path:match("^(.*)/[^/]*$") or ".", 448)
      if made == nil then return nil, tostring(why2) end
      -- Do not overwrite a file that another run created and serves.
      local wrote, why3 = Fs.write_new(path, Codec.hex(bytes) .. "\n", 384)
      if wrote == nil and why3.errno ~= sys.EEXIST then return nil, tostring(why3) end
    end
    return ProxyLine.secret(path)
  end,
  last = shared.last,
  launch = shared.run,
  join = shared.connect,
  inside = shared.inside,
  proxied = shared.proxied,
  forward = shared.forward,
  exec = shared.exec,
  machine = machine,
  find = function(name: string): string?
    local path, _ = Proc.find(name)
    if path == nil or Fs.stat(path) == nil then return nil end
    return path
  end,
  snap = function(path: string): string?
    local home = Env.get("HOME")
    if home == nil or home == "" then return nil end
    return verb.snap_of(path, home)
  end,
  policy = function(path: string): string? return verb.policy_of(path, "") end,
  darwin = function(): boolean
    local names, _ = sys.uname()
    return names ~= nil and names.sysname == "Darwin"
  end,
  forced = function(domain: string, app: string): string?
    if domain == DOMAINS["firefox"] then
      local at = if app:find("/", 1, true) ~= nil then app:gsub("/Contents/.*$", "")
        else "/Applications/" .. app:gsub("%.app$", "") .. ".app" end
      local bundled = at:gsub("/+$", "") .. "/Contents/Resources/distribution/policies.json"
      if sets_proxy(bundled) then return bundled end
    end
    local base <const> = "/Library/Managed Preferences"
    local dirs: mut {string} = { base }
    local user = Env.get("USER")
    if user ~= nil and user ~= "" then table.insert(dirs, 1, base .. "/" .. user) end
    return verb.forced_in(dirs, domain)
  end,
}

--- The reason a command line is refused and its exit code.
local record Miss
  why: string
  code: integer
end

--- Returns the command line for the browser `name` (or the default if nil) up to its own flags, or nil and the reason
--- if it fails.
local function browser_of(io: verb.Io, name?: string): {string}?, Miss
  if name == "" then
    return nil, { why = "--browser takes an app's name or a path", code = bare.refused }
  end
  if not io.darwin() then
    local blocked: Miss? = nil
    for _, candidate in ipairs(if name ~= nil then { name } else LINUX end) do
      local path = io.find(candidate)
      if path ~= nil then
        local file = io.policy(path)
        if file == nil then return { path }, { why = "", code = bare.ok } end
        blocked = blocked or { why = file .. FORCED, code = bare.undone }
      end
    end
    if blocked ~= nil then return nil, blocked end
    return nil, { why = "no browser found (" .. (name or table.concat(LINUX, ", ")) .. "): give --browser",
      code = bare.undone }
  end
  local app = name or "Google Chrome"
  local program = if app:find("/", 1, true) ~= nil then linked(app) else app end
  -- Every edition of Firefox (`Firefox Nightly`) reads the same domain.
  local domain = if is_firefox({ program }) then DOMAINS["firefox"] else DOMAINS[called(program)] end
  local forced = if domain ~= nil then io.forced(domain, program) else nil end
  if forced ~= nil then
    return nil, { why = forced .. FORCED, code = bare.undone }
  end
  if app:find("/", 1, true) == nil or app:find("%.app/*$") ~= nil then
    return { OPEN, "-na", app, "--args" }, { why = "", code = bare.ok }
  end
  local path = io.find(app)
  if path == nil then
    return nil, { why = "no browser found (" .. app .. "): give --browser", code = bare.undone }
  end
  return { path }, { why = "", code = bare.ok }
end

--- Returns the node named by `parsed`, or nil and the reason the command line is refused.
local function node_of(io: verb.Io, parsed: Flags.Parsed): shared.Node?, Miss
  local hostname = parsed.values["--hostname"] or io.last() or "cosmic-proxy"
  if not hostname:find("^%w[%w-]*$") or hostname:find("-$") ~= nil or #hostname > 63 then
    return nil, { why = "--hostname takes one DNS label: letters, digits and inner hyphens", code = bare.refused }
  end
  local ephemeral = parsed.set["--ephemeral"] == true
  local state = parsed.values["--state"]
  if ephemeral and state ~= nil then
    return nil, { why = "--ephemeral keeps no state, so it takes no --state", code = bare.refused }
  end
  if state == "" then return nil, { why = "--state takes a directory", code = bare.refused } end
  if not ephemeral and state == nil then
    local base, why = io.data_dir()
    if base == nil then
      return nil, { why = "no default state directory (" .. why .. "); give --state", code = bare.refused }
    end
    state = base .. "/tailnet/" .. hostname
  end
  local control_key: Key.Public? = nil
  local key_text = parsed.values["--control-key"]
  if key_text ~= nil then
    local read, bad = TailKey.parse_public("machine", key_text)
    if read == nil then
      return nil, { why = "--control-key: " .. tostring(bad), code = bare.refused }
    end
    control_key = read
  end
  return { hostname = hostname, state = state, ephemeral = ephemeral, control_url = parsed.values["--control-url"],
    control_key = control_key, kept = parsed.values["--hostname"] ~= nil and parsed.values["--state"] == nil and not ephemeral },
    { why = "", code = bare.ok }
end

--- Returns the profile directory for the browser `argv`. It lives under `state`, except for a snap (which cannot read
--- hidden directories in the home directory), where it lives under the snap's own directory. Firefox uses a separate
--- directory from Chromium browsers.
local function profile_of(io: verb.Io, argv: {string}, state: string, hostname: string): string
  local snap = if argv[1] == OPEN then nil else io.snap(argv[1]!) end
  if snap ~= nil then return snap .. "/cosmic-tailnet/" .. hostname end
  return state .. (if is_firefox(argv) then "/firefox" else "/browser" end)
end

--- Returns the plan for `parsed`, or nil and the reason it is refused. The exit code is 2 for a bad command line and
--- 5 for an unreadable file.
local function plan_of(io: verb.Io, sub: string, parsed: Flags.Parsed): verb.Plan?, Miss
  if #parsed.words > 0 then
    return nil, { why = sub .. " takes no words, only options", code = bare.refused }
  end
  local browse = sub == "browse"
  local listen = parsed.values["--listen"]!
  local at, astray_listen = ProxyLine.listen(listen)
  if at == nil then return nil, { why = astray_listen, code = bare.refused } end
  local node, astray = node_of(io, parsed)
  if node == nil then return nil, astray end
  local hostname, state, ephemeral = node.hostname, node.state, node.ephemeral == true
  -- Check the browser before creating a password, so a refused command line creates no password.
  local browser: {string}? = nil
  local profile: string? = nil
  if browse then
    local found, miss = browser_of(io, parsed.values["--browser"])
    if found == nil then return nil, miss end
    browser = found
    profile = profile_of(io, found, state!, hostname)
  end
  local password: string? = nil
  local exit_node = parsed.values["--exit-node"]
  if exit_node == "" then
    return nil, { why = "--exit-node takes a node's name or address", code = bare.refused }
  end
  local config: Wireguard.Config? = nil
  local tunnel_file = parsed.values["--wireguard"]
  if tunnel_file == "" then
    return nil, { why = "--wireguard: an empty file name", code = bare.refused }
  end
  if tunnel_file ~= nil then
    local text, unread = io.read(tunnel_file)
    if text == nil then return nil, { why = "--wireguard: " .. unread, code = bare.undone } end
    local read, bad = Wireguard.decode(text)
    if read == nil then
      return nil, { why = "--wireguard: " .. tunnel_file .. ": " .. tostring(bad):gsub("^wireguard: ", ""), code = bare.undone }
    end
    config = read
    if exit_node ~= nil and Router.wireguard{ config = read }:carries_rest() then
      return nil, { why = "public hosts go through one of the two: --exit-node " .. exit_node .. ", or the tunnel of --wireguard " .. tunnel_file ..
          ", whose AllowedIPs take most addresses", code = bare.refused }
    end
  end
  local file = parsed.values["--password-file"]
  if file == "" then
    return nil, { why = "--password-file: an empty file name", code = bare.refused }
  end
  if file ~= nil then
    local first, why = ProxyLine.password(io.read, file)
    if first == nil then return nil, { why = "--password-file: " .. why, code = bare.undone } end
    password = first
  elseif browse then
    local kept = state! .. "/proxy-password"
    local first, why = ProxyLine.password(io.secret, kept)
    if first == nil then
      return nil, { why = "the browser's password: " .. why, code = bare.undone }
    end
    password = first
  elseif not Net.loopback(at.address.host!) then
    return nil, { why = "a proxy off the loopback (--listen " .. listen ..
        ") acts as this node's user for whoever reaches it: give --password-file", code = bare.refused }
  end
  return {
    listen = at.address, shown = at.shown, hostname = hostname,
    state = state, ephemeral = ephemeral, password = password, control_url = node.control_url, control_key = node.control_key,
    kept = node.kept, browser = browser, profile = profile, exit_node = exit_node, wireguard = config,
  }, { why = "", code = bare.ok }
end

verb.standard = standard

--- Returns the port number in `text` (1 to 65535), or nil if `text` is not a valid port.
local function port_of(text?: string): integer?
  if text == nil or text:find("^%d%d?%d?%d?%d?$") == nil then return nil end
  local port = math.tointeger(tonumber(text))
  if port == nil or port < 1 or port > 65535 then return nil end
  return port
end

--- Parses a `[port:]host:port` forwarding spec, or returns nil if invalid. An IPv6 host must be in brackets. If the
--- local port is omitted, it defaults to the remote port.
local function route_of(word: string): shared.Route?
  local here, rest = word:match("^(%d+):(.+:%d+)$")
  local host, far = (rest or word):match("^(.+):(%d+)$")
  local port = port_of(far)
  if host == nil or port == nil then return nil end
  local at = if here ~= nil then port_of(here) else port end
  local bare_host = host:match("^%[([%x:.]+)%]$")
  if bare_host == nil and (host:find("[%[%]:%s/@]") ~= nil or host:find("^%d+$") ~= nil) then
    return nil
  end
  if at == nil then return nil end
  return { at = at, host = bare_host or host, port = port }
end

--- Runs `cosmic tailscale run`, leaving the program's own arguments as they are.
local function run_program(io: verb.Io, parsed: Flags.Parsed, complain: function(line: string), err: function(line: string)): integer
  local words = parsed.rest or {}
  local name = words[1]
  if name == nil or name == "" then return refuse(complain, "run takes a program to run", "run") end
  local node, miss = node_of(io, parsed)
  if node == nil then return refuse(complain, miss.why, "run") end
  local path = io.find(name)
  if path == nil then
    complain("run: no program " .. bare.escape(name) .. " on PATH")
    return NOT_FOUND
  end
  return io.launch(node, { path, table.unpack(words, 2) }, err)
end

--- Runs `cosmic tailscale proxy ...` or another command that joins a tailnet. Checks `line` (as read by
--- Flags.dispatch), runs the requested command, and returns the exit code described on the help page. `line` has path
--- `proxy`, `browse`, `run`, `connect`, `forward`, `exec` or `machine`. `io` provides what the command reads and
--- runs, and defaults to the process's own if nil.
function verb.run(line: verb_spec.Read, io?: verb.Io): integer
  local to = io or standard
  -- Each line may repeat a peer's or a file's words.
  local function err(said: string) to.err(TerminalText.lines(said)) end
  local complain = bare.complainer("tailscale", err)
  local sub, parsed = assert(line.path[1]), line.line
  if sub == "run" then return run_program(to, parsed, complain, err) end
  if sub == "connect" then
    local host, port = parsed.words[1], parsed.words[2]
    local number = port_of(port)
    if host == nil or host == "" or number == nil or #parsed.words > 2 then
      return refuse(complain, "connect takes a host and a port, as ssh's ProxyCommand gives them: connect %h %p", sub)
    end
    -- A node named on the command line may differ from the enclosing `run`'s node.
    if to.inside() and parsed.values["--hostname"] == nil and parsed.values["--state"] == nil then
      return to.join(nil, host, number, err)
    end
    local node, astray = node_of(to, parsed)
    if node == nil then return refuse(complain, astray.why, sub) end
    return to.join(node.state, host, number, err)
  end
  if sub == "forward" then
    local routes: mut {shared.Route} = {}
    for _, word in ipairs(parsed.words) do
      local route = route_of(word)
      if route == nil then
        return refuse(complain, "forward takes [port:]host:port, such as db:5432 or 15432:db:5432, not " ..
            bare.shown(bare.escape(word)), sub)
      end
      routes[#routes + 1] = route
    end
    if #routes == 0 then
      return refuse(complain, "forward takes [port:]host:port, one or more", sub)
    end
    local node, astray = node_of(to, parsed)
    if node == nil then return refuse(complain, astray.why, sub) end
    return to.forward(node, routes, err)
  end
  if sub == "exec" or sub == "machine" then
    local port = port_of(parsed.values["--port"])
    if port == nil then return refuse(complain, "--port takes a port, 1 to 65535", sub) end
    local host = parsed.words[1]
    if sub == "machine" and host ~= nil then
      return refuse(complain, "machine takes no words, only options", sub)
    end
    local words = parsed.rest or {}
    if sub == "exec" and (host == nil or host == "" or #parsed.words > 1 or #words == 0) then
      return refuse(complain, "exec takes a host and the words of a cosmic command, such as sh -c 'make test'", sub)
    end
    -- A node named on the command line may differ from the proxy's node.
    local names_node = parsed.values["--hostname"] ~= nil or parsed.values["--state"] ~= nil or parsed.values["--control-url"] ~= nil or
      parsed.values["--control-key"] ~= nil
    if sub == "exec" and not names_node and to.proxied(host!) then
      return to.exec(nil, host!, port, words, err)
    end
    local node, astray = node_of(to, parsed)
    if node == nil then return refuse(complain, astray.why, sub) end
    if sub == "machine" then return to.machine(node, port, err) end
    return to.exec(node, host!, port, words, err)
  end
  local plan, miss = plan_of(to, sub, parsed)
  if plan == nil then
    if miss.code == bare.refused then return refuse(complain, miss.why, sub) end
    complain(miss.why)
    return miss.code
  end
  if plan.browser ~= nil and parsed.values["--password-file"] == nil then
    err("cosmic: tailscale: the browser asks once a session for the proxy's password (any user name), kept in " ..
        assert(plan.state) .. "/proxy-password")
  end
  return to.serve(plan, err)
end

return verb
