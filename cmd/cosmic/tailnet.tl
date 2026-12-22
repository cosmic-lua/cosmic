--- `cosmic tailnet proxy`: a node of a tailnet in this process
--- ([`cosmic.tailnet`]) and a proxy into it ([`cosmic.tailnet.proxy`]),
--- for a machine where Tailscale is not installed. The help page
--- ([`cmd.cosmic.help.tailnet`]) says what it serves.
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
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Proxy = require("cosmic.tailnet.proxy")
local Tailnet = require("cosmic.tailnet")
local bare = require("internal.build.bare")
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
  end
end

--- The most clients served at once: each holds a descriptor, and
--- macOS gives a process 256 by default. One more waits for one to close.
local CONNECTIONS <const> = 128

--- Refuses the line on `complain`: why, then the usage line.
local function refuse(complain: function(line: string), why: string): integer
  return Flags.refuser(Verb, "cosmic tailnet", complain)(why, "proxy")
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
      say("to sign this node in, visit " .. url)
    end,
    log = say,
  }
  local password = plan.password
  local pac = function(): string
    return Proxy.pac(plan.shown, Proxy.suffix(node))
  end
  local stats: Proxy.Stats = { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  local status = function(): string
    return bare.escape(Proxy.report(node, stats), { strict_utf8 = true, keep_tab_newline = true })
  end
  -- Listened at before the node is up, so a port in use is found before a sign-in.
  local listener, refused = Net.listen(plan.listen)
  if listener == nil then
    node:close()
    err("cosmic: tailnet: " .. tostring(refused))
    return bare.undone
  end
  local ok, why = Net.serve{
    listeners = {},
    listening = { listener },
    limits = { connections = CONNECTIONS },
    on_start = function(): (true) | (nil, Failure)
      return node:up()
    end,
    on_end = function() node:close() end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      local pac_line = "; PAC file at http://" .. plan.shown .. "/proxy.pac, status at http://" .. plan.shown ..
        "/status"
      -- Whoever reaches the port acts as the node.
      local open_line = if password == nil then "; any program on this machine may use it" else "" end
      err(("cosmic: tailnet: %s is on the tailnet as %s; proxy (HTTP CONNECT, SOCKS5) at %s%s%s"):format(
        plan.hostname, table.concat(node:addresses(), " "), plan.shown, pac_line, open_line))
    end,
    serve = function(conn: Net.Conn)
      Proxy.serve(conn, {
        dial = Proxy.tailnet(node), password = password, pac = pac, status = status, stats = stats,
        log = say,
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

local standard: verb.Io = {
  err = bare.err,
  read = function(path: string): string?, string
    local st, trouble = Fs.stat(path)
    if st == nil then return nil, tostring(trouble) end
    if st.mode & 0x3f ~= 0 then
      return nil, path .. ": its group or others may read it (chmod 600 it)"
    end
    local text, why = Fs.read(path, 4096)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  data_dir = function(): string?, string
    local dir, why = Fs.data_dir("cosmic", { make = false })
    if dir == nil then return nil, tostring(why) end
    return dir, ""
  end,
  serve = serve,
}

--- Why a line is refused, and the exit code.
local record Miss
  why: string
  code: integer
end

--- What the parsed line asks for, or nil and why it is refused (with
--- the exit code: 2 for the line, 5 for a file that could not be read).
local function plan_of(io: verb.Io, parsed: Flags.Parsed): verb.Plan?, Miss
  if #parsed.words > 0 then
    return nil, { why = "proxy takes no words, only options", code = bare.refused }
  end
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
  elseif not Net.is_loopback(host) then
    return nil, { why = "a proxy off the loopback (--listen " .. listen ..
        ") acts as this node's user for whoever reaches it: give --password-file", code = bare.refused }
  end
  return {
    listen = Net.tcp(host, port), shown = Ip.endpoint_text(bytes, port), hostname = hostname,
    state = state, ephemeral = ephemeral, password = password, control_url = parsed.values["--control-url"],
  }, { why = "", code = bare.ok }
end

--- `cosmic tailnet proxy ...`: checks the line and serves the proxy;
--- the exit code as the module's header says.
--- @param argv the command line, `tailnet` at slot 1
--- @param io what it reads and runs; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  local complain = bare.complainer("tailnet", to.err)
  local sub = argv[2]
  local described = if sub ~= nil and Verb.subcommands ~= nil then Verb.subcommands[sub] else nil end
  if described == nil then
    return refuse(complain, if sub == nil then "name proxy" else "no subcommand " .. sub end)
  end
  local parsed, trouble = Flags.parse(argv, 3, described.spec or {})
  if parsed == nil then return refuse(complain, "proxy: " .. trouble) end
  local plan, miss = plan_of(to, parsed)
  if plan == nil then
    if miss.code == bare.refused then return refuse(complain, miss.why) end
    complain(miss.why)
    return miss.code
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
  takes = "proxy and its options",
  exits = "`tailnet` proxy runs until it is stopped; it exits 0 on a stop, 2 when it refuses its command line, 5 when the node could not join, the port could not be listened at, or the password file could not be read or its group or others may read it.",
  passthrough = "it serves until stopped, so its exit status is the verdict (cmd/cosmic/tailnet_test.tl)",
}

return verb
