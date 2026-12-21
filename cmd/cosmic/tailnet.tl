--- `cosmic tailnet proxy`: a node of a tailnet in this process
--- ([`cosmic.tailnet`]) and a proxy into it ([`cosmic.tailnet.proxy`]),
--- for a machine where Tailscale is not installed. `cosmic tailnet
--- browse` serves the same and opens a browser with a profile of its own
--- at it. The help page ([`cmd.cosmic.help.tailnet`]) says what each does.
---
--- The command line is checked before the node starts: `--listen` is a
--- numeric `host:port` (`[::1]:1080` for IPv6), one off the loopback
--- needs `--password-file`, whose first line (its trailing newline
--- dropped) is 1 to 255 bytes, and `--ephemeral` keeps no `--state`.
--- The state is `$XDG_DATA_HOME/cosmic/tailnet/<hostname>` by default
--- (`~/.local/share/...`), on macOS as on Linux.
---
--- Exit 0 is a stop (SIGINT, SIGTERM), 2 a command line it refuses, 5 a
--- node that could not join or a port that could not be listened at.
--- Complaints go to standard error as `cosmic: tailnet: ...`. Its
--- `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.tailnet")
local type Failure = require("cosmic.failure")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Proxy = require("cosmic.tailnet.proxy")
local Rand = require("cosmic.rand")
local Tailnet = require("cosmic.tailnet")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic tailnet` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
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
    password?: string
    control_url?: string
    --- For `browse`: the browser's command line up to its own flags
    --- (`open -na "Google Chrome" --args` on macOS); nil for `proxy`.
    browser?: {string}
    --- For `browse`: the browser's own profile, in the state.
    profile?: string
  end
  --- What `run` reads and runs: what a test stands in for.
  record Io
    --- Where a complaint line goes, without its newline.
    err: function(line: string)
    --- Reads a file whole ([`Fs.read`]), refused where its group or others
    --- may read it.
    read: function(path: string): string?, string
    --- The default state's base: [`Fs.data_dir`] of `cosmic`, not made.
    data_dir: function(): string?, string
    --- Runs the plan until it stops, saying why on `err` where it failed:
    --- the exit code.
    serve: function(plan: verb.Plan, err: function(line: string)): integer
    --- The password kept at `path` for `browse`, made (random, mode
    --- 600) where there is none.
    secret: function(path: string): string?, string
    --- Where the program `name` is ([`Proc.find`]); nil where nowhere.
    find: function(name: string): string?
    --- Whether this is macOS.
    darwin: function(): boolean
    --- A file of a browser's managed policy that sets a proxy, which its
    --- own flags cannot override, for its preference domain
    --- (`com.google.Chrome`); nil where none does.
    forced: function(domain: string): string?
  end
  --- The process's own [`Io`].
  standard: Io
end

--- The most clients served at once: each holds a descriptor, and
--- macOS gives a process 256 by default. One more waits for one to close.
local CONNECTIONS <const> = 128

--- macOS's program that opens an app.
local OPEN <const> = "/usr/bin/open"

--- The preference domain that holds each Chromium browser's managed
--- policy, by its app's name in lower case.
local DOMAINS: {string: string} = {
  ["google chrome"] = "com.google.Chrome",
  chromium = "org.chromium.Chromium",
  ["brave browser"] = "com.brave.Browser",
  ["microsoft edge"] = "com.microsoft.Edge",
  vivaldi = "com.vivaldi.Vivaldi",
}

--- Refuses the line on `complain`: why, then the usage line.
local function refuse(complain: function(line: string), why: string, sub?: string): integer
  return Flags.refuser(Verb, "cosmic tailnet", complain)(why, sub or "proxy")
end

--- Opens `url` in the plan's browser, its PAC file the proxy's, and
--- waits for the program that opens it to end: at once for macOS's
--- `open`, with the browser for one run directly. Says why on `err`
--- where it could not start or failed. In a task that is cancelled, it
--- ends the program and returns.
function verb.show(plan: verb.Plan, url: string, err: function(line: string))
  local profile = assert(plan.profile)
  local made, made_why = Fs.mkdirs(profile, 448)
  -- An app `open` starts runs in `/`, not here, so its profile's path is whole.
  local whole, whole_why = Fs.absolute(profile)
  if whole == nil then
    err("cosmic: tailnet: the browser's profile: " .. tostring(if made == nil then made_why else whole_why end))
    return
  end
  local argv: mut {string} = { table.unpack(assert(plan.browser)) }
  for _, flag in ipairs({
      "--user-data-dir=" .. whole, "--proxy-pac-url=http://" .. plan.shown .. "/proxy.pac",
      "--no-first-run", "--no-default-browser-check", url,
  }) do
    argv[#argv + 1] = flag
  end
  -- The node's key is no business of the browser's.
  local env = Env.all()
  env["TS_AUTHKEY"] = nil
  env["TS_AUTH_KEY"] = nil
  -- `open` says on stderr why it opened nothing; a browser's own is noise.
  local child <close>, why = Child.start(argv, {
    timeout_ns = Child.FOREVER, env = env, stdin = "null", stdout = "null",
    stderr = if argv[1] == OPEN then nil else "null" end,
  })
  if child == nil then
    err("cosmic: tailnet: could not open the browser: " .. tostring(why))
    return
  end
  local result, _ = child:wait()
  if result ~= nil and not result.ok then
    local how = if result.code ~= nil then "exit " .. tostring(result.code) else "signal " .. tostring(result.signal) end
    err("cosmic: tailnet: the browser did not open, or failed (" .. how .. ")")
  end
end

--- Whether a proxy already serves the plan's address: its PAC file
--- answers there.
function verb.serves(plan: verb.Plan): boolean
  local got, _ = Http.get("http://" .. plan.shown .. "/proxy.pac", { timeout_ns = Clock.seconds(3) })
  return got ~= nil and got.status == 200 and got.body:find("FindProxyForURL", 1, true) ~= nil
end

--- Joins the tailnet and serves the proxy until a signal stops it.
local function serve(plan: verb.Plan, err: function(line: string)): integer
  -- Lines quote what control and clients sent.
  local function say(line: string)
    err("cosmic: tailnet: " .. bare.escape(line, { strict_utf8 = true }))
  end
  local node = Tailnet.new{
    hostname = plan.hostname, state = plan.state, ephemeral = plan.ephemeral, control_url = plan.control_url,
    on_login_url = function(url: string)
      -- Not opened in the plan's browser: its PAC file is not served
      -- until the node is up, which this sign-in is for.
      say("to sign this node in, visit " .. url)
    end,
    log = say,
  }
  local password = plan.password
  local pac = function(): string
    return Proxy.pac(plan.shown, Proxy.suffix(node))
  end
  local stats: Proxy.Stats = { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  -- A peer's name is its owner's to choose, and `curl` may show it to a terminal.
  local function shown(page: string): string
    return bare.escape(page, { strict_utf8 = true, keep_tab_newline = true })
  end
  local status = function(): string return shown(Proxy.report(node, stats)) end
  local home = function(): string return shown(Proxy.home(node, stats)) end
  local own = function(host: string): boolean return Proxy.own(node, host) end
  -- Listened at before the node is up, so a port in use is found before a sign-in.
  local listener, refused = Net.listen(plan.listen)
  if listener == nil then
    node:close()
    if plan.browser ~= nil and verb.serves(plan) then
      err("cosmic: tailnet: a proxy already serves at " .. plan.shown .. ": opening the browser to it (its password is the one it was started with)")
      verb.show(plan, "http://" .. plan.hostname:lower() .. "/", err)
      return bare.ok
    end
    err("cosmic: tailnet: " .. tostring(refused))
    return bare.undone
  end
  local browser: Poll.Task? = nil
  local ok, why = Net.serve{
    listeners = {},
    listening = { listener },
    limits = { connections = CONNECTIONS },
    on_start = function(): (true) | (nil, Failure)
      return node:up()
    end,
    on_end = function()
      local task = browser
      if task ~= nil then task:cancel() end
      node:close()
    end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      local pac_line = "; PAC file at http://" .. plan.shown .. "/proxy.pac, status at http://" .. plan.shown ..
        "/status"
      -- Whoever reaches the port acts as the node.
      local open_line = if password == nil then "; any program on this machine may use it" else "" end
      err(("cosmic: tailnet: %s is on the tailnet as %s; proxy (HTTP CONNECT, SOCKS5) at %s%s%s"):format(
        plan.hostname, table.concat(node:addresses(), " "), plan.shown, pac_line, open_line))
      if plan.browser ~= nil then
        local url = "http://" .. Proxy.own_name(node, plan.hostname) .. "/"
        browser = Poll.spawn(function() verb.show(plan, url, err) end)
      end
    end,
    serve = function(conn: Net.Conn)
      Proxy.serve(conn, {
        dial = Proxy.tailnet(node), password = password, pac = pac, status = status, home = home, own = own,
        stats = stats, log = say,
      })
    end,
    grace_ns = 0,
    -- A failure's stack is many lines.
    on_error = function(trouble: string)
      err("cosmic: tailnet: " .. bare.escape(trouble, { strict_utf8 = true, keep_tab_newline = true }))
    end,
  }
  if ok == nil then
    say(tostring(why))
    return bare.undone
  end
  return bare.ok
end

--- Reads `path` whole, refused where its group or others may read it.
local function standard_read(path: string): string?, string
  local st, trouble = Fs.stat(path)
  if st == nil then return nil, tostring(trouble) end
  if st.mode & 0x3f ~= 0 then
    return nil, path .. ": its group or others may read it (chmod 600 it)"
  end
  local text, why = Fs.read(path, 4096)
  if text == nil then return nil, tostring(why) end
  return text, ""
end

--- The managed-policy file of a browser in `dirs` that sets a proxy
--- (`ProxyMode`, `ProxyServer`, `ProxyPacUrl`, `ProxySettings`), for the
--- preference domain `domain` (`com.google.Chrome`); nil where none does.
--- A policy set from Google's cloud console holds no such file.
function verb.forced_in(dirs: {string}, domain: string): string?
  for _, dir in ipairs(dirs) do
    local path = dir .. "/" .. domain .. ".plist"
    local text, _ = Fs.read(path, 1 << 20)
    if text ~= nil then
      for _, key in ipairs({ "ProxyMode", "ProxyServer", "ProxyPacUrl", "ProxySettings" }) do
        if text:find(key, 1, true) ~= nil then return path end
      end
    end
  end
  return nil
end

local standard: verb.Io = {
  err = bare.err,
  read = standard_read,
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
      -- Never over the one another run just made, which that run serves.
      local wrote, why3 = Fs.write_new(path, Codec.hex(bytes) .. "\n", 384)
      if wrote == nil and why3.errno ~= sys.EEXIST then return nil, tostring(why3) end
    end
    return standard_read(path)
  end,
  find = function(name: string): string?
    local path, _ = Proc.find(name)
    if path == nil or Fs.stat(path) == nil then return nil end
    return path
  end,
  darwin = function(): boolean
    local names, _ = sys.uname()
    return names ~= nil and names.sysname == "Darwin"
  end,
  forced = function(domain: string): string?
    local base <const> = "/Library/Managed Preferences"
    local dirs: mut {string} = { base }
    local user = Env.get("USER")
    if user ~= nil and user ~= "" then table.insert(dirs, 1, base .. "/" .. user) end
    return verb.forced_in(dirs, domain)
  end,
}

--- Why a line is refused, and the exit code.
local record Miss
  why: string
  code: integer
end

--- The command line of the browser `name` (the default where nil) up to
--- its own flags, or nil and why there is none.
local function browser_of(io: verb.Io, name?: string): {string}?, Miss
  if name == "" then
    return nil, { why = "--browser takes an app's name or a path", code = bare.refused }
  end
  if not io.darwin() then
    for _, candidate in ipairs(if name ~= nil then { name } else { "google-chrome", "chromium", "chromium-browser" } end) do
      local path = io.find(candidate)
      if path ~= nil then return { path }, { why = "", code = bare.ok } end
    end
    return nil, { why = "no browser found (" .. (name or "google-chrome, chromium") .. "): give --browser",
      code = bare.undone }
  end
  local app = name or "Google Chrome"
  local called = app:gsub("/+$", ""):match("[^/]*$")!:lower():gsub("%.app$", "")
  local domain = DOMAINS[called]
  local forced = if domain ~= nil then io.forced(domain) else nil end
  if forced ~= nil then
    return nil, { why = forced .. " sets the browser's proxy, which its own flags cannot override: give " ..
        "--browser another Chromium browser", code = bare.undone }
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

--- What the parsed line asks for, or nil and why it is refused (with
--- the exit code: 2 for the line, 5 for a file that could not be read).
local function plan_of(io: verb.Io, sub: string, parsed: Flags.Parsed): verb.Plan?, Miss
  if #parsed.words > 0 then
    return nil, { why = sub .. " takes no words, only options", code = bare.refused }
  end
  local browse = sub == "browse"
  local listen = parsed.values["--listen"]!
  local bytes, port = Ip.endpoint(listen)
  if bytes == nil or port == 0 then
    return nil, { why = "--listen takes a numeric host:port, such as 127.0.0.1:1080 or [::1]:1080", code = bare.refused }
  end
  local host = Ip.text(bytes)
  local hostname = parsed.values["--hostname"]!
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
  -- Before the password, which a refused line makes none of.
  local browser: {string}? = nil
  if browse then
    local found, miss = browser_of(io, parsed.values["--browser"])
    if found == nil then return nil, miss end
    browser = found
  end
  local password: string? = nil
  local file = parsed.values["--password-file"]
  if file ~= nil then
    local text, why = io.read(file)
    if text == nil then return nil, { why = "--password-file: " .. why, code = bare.undone } end
    local first = text:match("^[^\n]*")!:gsub("\r$", "")
    if #first == 0 or #first > 255 then
      return nil, { why = "--password-file: its first line is the password, 1 to 255 bytes", code = bare.refused }
    end
    password = first
  elseif browse then
    local kept = state! .. "/proxy-password"
    local text, why = io.secret(kept)
    if text == nil then
      return nil, { why = "the browser's password: " .. why, code = bare.undone }
    end
    local first = text:match("^[^\n]*")!:gsub("\r$", "")
    if #first == 0 or #first > 255 then
      return nil, { why = kept .. ": its first line is the password, 1 to 255 bytes", code = bare.undone }
    end
    password = first
  elseif not Net.is_loopback(host) then
    return nil, { why = "a proxy off the loopback (--listen " .. listen ..
        ") acts as this node's user for whoever reaches it: give --password-file", code = bare.refused }
  end
  return {
    listen = Net.tcp(host, port), shown = Ip.endpoint_text(bytes, port), hostname = hostname,
    state = state, ephemeral = ephemeral, password = password, control_url = parsed.values["--control-url"],
    browser = browser, profile = if browse then state! .. "/browser" else nil end,
  }, { why = "", code = bare.ok }
end

verb.standard = standard

--- `cosmic tailnet proxy ...` or `browse ...`: checks the line and
--- serves the proxy; the exit code as the module's header says.
--- @param argv the command line, `tailnet` at slot 1
--- @param io what it reads and runs; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  local complain = bare.complainer("tailnet", to.err)
  local sub = argv[2]
  local described = if sub ~= nil and Verb.subcommands ~= nil then Verb.subcommands[sub] else nil end
  if described == nil then
    return refuse(complain, if sub == nil then "name proxy or browse" else "no subcommand " .. sub end)
  end
  local parsed, trouble = Flags.parse(argv, 3, described.spec or {})
  if parsed == nil then return refuse(complain, sub! .. ": " .. trouble, sub) end
  local plan, miss = plan_of(to, sub!, parsed)
  if plan == nil then
    if miss.code == bare.refused then return refuse(complain, miss.why, sub) end
    complain(miss.why)
    return miss.code
  end
  if plan.browser ~= nil and parsed.values["--password-file"] == nil then
    to.err("cosmic: tailnet: the browser asks once a session for the proxy's password (any user name), kept in " ..
        assert(plan.state) .. "/proxy-password")
  end
  return to.serve(plan, to.err)
end

--- The `tailnet` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "tailnet",
  guide = "more quick tools",
  tests = { "cmd.cosmic.tailnet_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  bare = true,
  takes = "proxy or browse, and its options",
  exits = "`tailnet` proxy and browse run until stopped; they exit 0 on a stop, 2 when they refuse the command line, 5 when the node could not join, the port could not be listened at, or the password file could not be read or its group or others may read it, and for browse when no browser is found or a managed policy sets its proxy.",
  passthrough = "it serves until stopped, so its exit status is the verdict (cmd/cosmic/tailnet_test.tl)",
}

return verb
