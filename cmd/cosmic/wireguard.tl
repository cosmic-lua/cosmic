--- `cosmic wireguard proxy <file>`: a WireGuard tunnel in this process ([`cosmic.wireguard`]) and a proxy into it
--- ([`cosmic.net.proxy`]), for a machine with no root or no WireGuard. The help page ([`cmd.cosmic.help.wireguard`])
--- says what it does.
---
--- The command line, the config and the password are read before anything starts. The config holds a private key. No
--- error message quotes it, and the file is refused if group or others can read it.
---
--- Exit codes:
---
--- - 0: stopped by SIGINT or SIGTERM.
--- - 2: refused command line.
--- - 5: unreadable or refused file, tunnel or port that failed to come up, or a certificate the relay could not get
---   or keep.
---
--- Errors go to standard error as `cosmic: wireguard: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.
--- `cosmic wireguard relay` lives in [`cmd.cosmic.wireguard_relay`] and uses the same exit codes.

local Verb = require("cmd.cosmic.help.wireguard")
local type Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Net = require("cosmic.net")
local Proxy = require("cosmic.net.proxy")
local PageOnly = require("cmd.cosmic.page_only")
local ProxyLine = require("cmd.cosmic.proxy_line")
local TerminalText = require("cosmic.terminal_text")
local Wireguard = require("cosmic.wireguard")
local WireguardRelay = require("cmd.cosmic.wireguard_relay")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic wireguard` verb.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- What a checked command line asks for.
  record Plan
    config: Wireguard.Config
    --- Where the proxy listens.
    at: ProxyLine.At
    password?: string
  end
  --- What `run` reads and runs. A test supplies its own.
  record Io
    --- Writes to standard output: a help page.
    out: function(text: string): boolean, string
    --- Where a complaint line goes, without its newline.
    err: function(line: string)
    --- Reads a whole file that holds a secret ([`ProxyLine.secret`]).
    read: function(path: string): string?, string
    --- Runs `plan` until it stops and returns the exit code. On failure, writes the reason to `err`.
    serve: function(plan: verb.Plan, err: function(line: string)): integer
    --- As `serve`, for a relay's plan.
    relay: function(plan: WireguardRelay.Plan, err: function(line: string)): integer
  end
end

--- The most clients served at once, matching `cosmic tailscale proxy`.
local CONNECTIONS <const> = 128
--- The longest a tunnel may stay idle. An ssh session can stay open for days.
local IDLE_NS <const> = Clock.hours(7 * 24)

--- Brings the tunnel up and serves the proxy until a signal stops it. Calls `on_ready` with the address the proxy
--- listens on and the server.
function verb.serve(plan: verb.Plan, err: function(line: string), on_ready?: function(at: Net.Address, server: Net.Server)): integer
  -- A line may contain text from a peer's name server or a client.
  local function say(line: string)
    err("cosmic: wireguard: " .. bare.escape((line:gsub("^wireguard: ", "")), { strict_utf8 = true }))
  end
  local made, bad = Wireguard.new(plan.config, { log = say })
  if made == nil then
    say(tostring(bad))
    return bare.undone
  end
  local tunnel <close> = made
  local listener, refused = Net.listen(plan.at.address)
  if listener == nil then
    say(tostring(refused))
    return bare.undone
  end
  local dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    return tunnel:dial(host, port, { timeout_ns = timeout_ns })
  end
  local ok, why = Net.serve{
    listeners = {},
    listening = { listener },
    limits = { connections = CONNECTIONS },
    on_start = function(): (true) | (nil, Failure) return tunnel:up() end,
    on_end = function() tunnel:close() end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      -- Whoever reaches the port acts as the tunnel's owner.
      local open_line = if plan.password == nil then "; any program on this machine may use it" else "" end
      say(("the tunnel is up as %s; proxy (HTTP CONNECT, SOCKS5) at %s%s"):format(
        table.concat(plan.config.addresses, " "), plan.at.shown, open_line))
      if on_ready ~= nil then on_ready(listener.address, server) end
    end,
    serve = function(conn: Net.Conn)
      Proxy.serve(conn, { dial = dial, password = plan.password, log = say, timeouts = { idle_ns = IDLE_NS } })
    end,
    grace_ns = 0,
    -- A failure's stack is many lines.
    on_error = function(trouble: string)
      err("cosmic: wireguard: " .. bare.escape(trouble, { strict_utf8 = true, keep_tab_newline = true }))
    end,
  }
  if ok == nil then
    say(tostring(why))
    return bare.undone
  end
  return bare.ok
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  read = ProxyLine.secret,
  serve = function(plan: verb.Plan, err: function(line: string)): integer
    return verb.serve(plan, err)
  end,
  relay = function(plan: WireguardRelay.Plan, err: function(line: string)): integer
    return WireguardRelay.serve(plan, err)
  end,
}

--- Runs the line Flags.dispatch read (`read`) and returns the exit code described in the module header.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  -- Each line may contain text from a file.
  local function err(said: string) to.err(TerminalText.lines(said)) end
  local complain = bare.complainer("wireguard", err)
  local parsed = read.line
  local word = read.path[1]!
  local elsewhere = PageOnly.refused("wireguard", word, complain)
  if elsewhere ~= nil then return elsewhere end
  local function refuse(why: string): integer
    return Flags.refuser(Verb, "cosmic wireguard", complain)(why, word)
  end
  if word == "relay" then
    return WireguardRelay.run(parsed, to.read, function(plan: WireguardRelay.Plan): integer
      return to.relay(plan, err)
    end, refuse, complain)
  end
  local path = parsed.words[1]
  if path == nil or #parsed.words > 1 then return refuse("proxy takes one config file") end
  if path == "" then return refuse(bare.empty_file) end
  local at, astray = ProxyLine.listen(parsed.values["--listen"]!)
  if at == nil then return refuse(astray) end
  local file = parsed.values["--password-file"]
  if file == "" then return refuse("--password-file: " .. bare.empty_file) end
  if file == nil and not Net.loopback(at.address.host!) then
    return refuse("a proxy off the loopback (--listen " .. at.shown ..
        ") acts as you in the tunnel for whoever reaches it: give --password-file")
  end
  local text, unread = to.read(path)
  if text == nil then
    complain(unread)
    return bare.undone
  end
  local config, bad = Wireguard.decode(text)
  if config == nil then
    complain(path .. ": " .. tostring(bad):gsub("^wireguard: ", ""))
    return bare.undone
  end
  local password: string? = nil
  if file ~= nil then
    local first, why = ProxyLine.password(to.read, file)
    if first == nil then
      complain("--password-file: " .. why)
      return bare.undone
    end
    password = first
  end
  return to.serve({ config = config, at = at, password = password }, err)
end

--- Runs `cosmic wireguard ...` and returns the exit code described in the module header. `argv` is the command line
--- with `wireguard` at slot 1. `io` supplies what the command reads and runs; when nil, the command uses the
--- process's own.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("wireguard", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `wireguard` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "wireguard",
  guide = "more quick tools",
  tests = { "cmd.cosmic.wireguard_test", "cmd.cosmic.wireguard_relay_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`wireguard` serves its proxy or relay until stopped. It exits 0 on a stop, 2 when it refuses the command line, and 5 when it refuses the config or token, cannot read a file or its group or others can read it, cannot bring up the tunnel or port, or has no certificate or directory to keep it in. Its up, down and status commands run only in a desktop terminal, and exit 5 elsewhere.",
  passthrough = "it serves until stopped, so its exit status is the verdict (cmd/cosmic/wireguard_test.tl)",
}

return verb
