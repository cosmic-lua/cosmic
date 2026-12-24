--- What the sandbox relay's starter reads and decides before the relay
--- starts (the relay's own side is [`internal.cosmic.relay_main`]), which
--- cosmic.child calls to start the relay: the relay's policy, the config
--- it is handed ([`relay.handover`]), the one lookup of the upstream
--- proxy's host, and, on macOS, the listeners of a relay on the host's
--- loopback ([`relay.hold_loopback`]). It sits here, not in
--- cosmic.relay.address or cosmic.relay.grant, because what it makes is
--- the sandbox's: a [`rules.Policy`] for the relay. Those two hold what the
--- relay and this starter share, and require nothing of cosmic.sandbox.
---
--- The relay connects and resolves itself on every platform, checking
--- each address against the grants and the address classes first
--- ([`internal.cosmic.relay_server`]):
---
--- - on macOS Seatbelt holds it under [`relay.policy`], whose
---   profile lets it connect anywhere, and it listens on the host's
---   loopback behind a token;
--- - on Linux Landlock and seccomp hold it under [`relay.policy`], started
---   in the host's network with inet sockets (`spawn`'s `online`), and it
---   serves the listeners the program binds in its own network, handed
---   over a channel.
---
--- Neither kernel holds where the relay connects: its own checks are the
--- only ones. The program's network is what holds the program.
---
--- The upstream proxy the caller's `https_proxy` names is resolved once,
--- by the starter ([`relay.resolved_upstream`]), and the relay is told its
--- addresses, which it never resolves again.
---
---     local handover = assert(relay.handover({ "api.github.com:443" }, {}))
---     print(handover.config.grants[1]) -- api.github.com:443

local Clock = require("cosmic.clock")
local Config = require("internal.cosmic.relay_config")
local Address = require("cosmic.relay.address")
local Ip = require("internal.cosmic.ip")
local Resolv = require("internal.cosmic.relay_resolv")
local type rules = require("cosmic.sandbox")
local rules_of = require("cosmic.sandbox")
local Codec = require("cosmic.codec")
local Trust = require("internal.cosmic.trust")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- The raw socket module, cosmic.net's too.
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

local record relay
  --- The listening sockets of a relay on the host's loopback, as macOS's
  --- start makes them ([`relay.loopback_listeners`]).
  record Loopback
    --- 127.0.0.1's, then ::1's where the host has an IPv6 loopback: each
    --- owns its descriptor, which the start hands on and then closes.
    sockets: {raw_socket.Socket}
    --- The port both are at.
    port: integer
  end
end

--- The upstream's lookup's whole time.
local RESOLVE_NS <const> = Clock.seconds(5)

--- The files the relay's resolver reads, each granted to the relay's
--- process where the host has it: the hosts file alone, which c-ares
--- reads as a lookup starts. The relay is handed the name servers its
--- starter read once ([`relay.handover`]'s `name_servers`), and a lookup
--- that names its servers reads no other resolver configuration
--- (resolv.conf, nsswitch.conf, the environment's, or on macOS configd's),
--- so none of it is granted. The servers are fixed for the relay's life:
--- a host that changes networks (Wi-Fi, a VPN) keeps asking the ones it
--- had when the relay started.
local RELAY_FILES <const>: {string} = { "/etc/hosts" }

--- The policy the relay's process is started under, on the database at
--- `database` (whose SHA-256 is `digest`, in hex): this program's core on
--- it, the hosts file read-only, and no promise beyond the basics a
--- policy gives. On Linux it has a pid namespace of its own; on macOS,
--- where Seatbelt holds it (`seatbelt`, [`Seatbelt.compile`]), the
--- "system" profile its core loads from. Its network is not the policy's
--- to say: the start of the relay gives it inet sockets in the host's own
--- network (`spawn`'s `online`), or on macOS what
--- [`Seatbelt.Options.serves_relay`] names, since it connects and
--- resolves itself, and no filter then holds where it connects, what it
--- sends over UDP, or what it binds and listens at.
--- @param database string The relay's sealed database
--- @param digest string The database's SHA-256, in hex
--- @param seatbelt boolean|nil Whether Seatbelt holds it (macOS)
--- @return rules.Policy The policy
function relay.policy(database: string, digest: string, seatbelt?: boolean): rules.Policy
  local grants: mut {rules.Grant} = {}
  for _, file in ipairs(RELAY_FILES) do
    local there, _ = sys.stat(file)
    if there ~= nil then grants[#grants + 1] = { path = file, letters = "r" } end
  end
  local held: rules.Database = { path = database, sha256 = digest }
  if seatbelt == true then
    grants[#grants + 1] = { profile = "system" }
    return { setup = { database = held }, grants = grants }
  end
  return { setup = { database = held }, isolate = { "proc" }, grants = grants }
end

--- How many ports [`relay.loopback_listeners`] tries before it gives up
--- finding one free on both loopbacks.
local LOOPBACK_TRIES <const> = 16

--- How many connections may wait at a relay's listener to be accepted.
local LOOPBACK_BACKLOG <const> = 128

--- Listening sockets at one port of 127.0.0.1 the kernel chooses and the
--- same port of ::1, for a relay on the host's loopback (macOS's start).
--- A program's profile allows it `localhost:PORT`, which Seatbelt reads as
--- both addresses, so a port of either that another process held would be
--- reachable from the program: the start holds both, and hands them to the
--- relay, so the port stays this sandbox's while either lives. Never hand
--- one to the program: Seatbelt does not refuse accept() on an inherited
--- listener, and any user of the host can connect to the port. Neither is bound with SO_REUSEPORT, so no other socket can
--- take the same address and port meanwhile. Where the port is taken on
--- ::1 another is tried, at most 16 times. Where the host has no IPv6
--- loopback (no port of ::1 can be bound) the 127.0.0.1 socket is alone:
--- no process can listen on ::1 there either, so the program's connects to
--- it reach nothing. Nil and why where no port is free on both.
--- @return relay.Loopback|nil The sockets and their port
--- @return string Why there are none, "" otherwise
function relay.loopback_listeners(): relay.Loopback?, string
  local last = ""
  for _ = 1, LOOPBACK_TRIES do
    local v4, why = raw.listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, LOOPBACK_BACKLOG)
    if v4 == nil then return nil, "127.0.0.1: " .. why end
    local bound, bound_why = raw.bound(v4:fd())
    if bound == nil then
      local _, _ = v4:close()
      return nil, "127.0.0.1: " .. bound_why
    end
    local port = bound.port
    if port == nil then
      local _, _ = v4:close()
      return nil, "127.0.0.1: the kernel bound no port"
    end
    local v6, v6_why, errno = raw.listen({ kind = "tcp", host = "::1", port = port }, LOOPBACK_BACKLOG)
    if v6 ~= nil then return { sockets = { v4, v6 }, port = port }, "" end
    if errno ~= raw.EADDRINUSE then
      -- Another port of ::1 says whether this one is refused or ::1 is not there.
      local probe, _ = raw.listen({ kind = "tcp", host = "::1", port = 0 }, 1)
      if probe == nil then return { sockets = { v4 }, port = port }, "" end
      local _, _ = probe:close()
    end
    local _, _ = v4:close()
    last = v6_why
  end
  return nil, "no port of 127.0.0.1 the kernel chose was free on ::1 too, in " ..
    String.counted(LOOPBACK_TRIES, "try", "tries") .. ": " .. last
end

--- The bounds of a secret's length: a shorter one could be found in a reply by chance.
local SECRET_LEAST <const>, SECRET_MOST <const> = 16, 8192

--- The secrets of `merged`'s `credential` grants, read from this process's
--- environment, each variable's with one new placeholder of the same
--- length. Nil and why where a variable is not set, holds what no header
--- carries, or is given to the program by another field too.
--- @param merged rules.Policy The merged policy
--- @return {Config.Credential}|nil One for each grant, in its order
--- @return string Why the start cannot go on, "" otherwise
function relay.credentials(merged: rules.Policy): {Config.Credential}?, string
  local out: mut {Config.Credential} = {}
  local placeholders: mut {string: string} = {}
  for _, grant in ipairs(rules_of.credentials(merged)) do
    local name = grant.credential
    local about = "credential " .. name
    local passed = (merged.setup or {}).set_env or {}
    local known = passed[name] ~= nil
    for _, other in ipairs(rules_of.env(merged)) do
      if other == name then known = true end
    end
    if known then
      return nil, about .. ": env or set_env gives the program " .. name .. " too, where it is to have a placeholder"
    end
    local value = sys.getenv(name)
    if value == nil or value == "" then
      return nil, about .. ": " .. name .. " is not set in this process's environment"
    end
    if #value < SECRET_LEAST or #value > SECRET_MOST or value:find("[^!-~]") ~= nil then
      return nil, about .. ": the value of " .. name .. " is not " .. tostring(SECRET_LEAST) .. " to " ..
        tostring(SECRET_MOST) .. " bytes of visible ASCII with no space or newline, as a header carries it"
    end
    local placeholder = placeholders[name]
    if placeholder == nil then
      local bytes, why = sys.entropy((#value + 1) // 2)
      if bytes == nil then return nil, about .. ": " .. why end
      placeholder = Codec.hex(bytes):sub(1, #value)
      placeholders[name] = placeholder
    end
    for _, one in ipairs(out) do
      -- In a reply that comes in pieces, the shorter one would be hidden and the rest of the longer one shown.
      if one.host == grant.host and one.value ~= value and
          (one.value:find(value, 1, true) ~= nil or value:find(one.value, 1, true) ~= nil) then
        return nil, about .. ": one of the values of " .. name .. " and " .. one.name .. " holds the other, so " ..
          grant.host .. " may have only one of them"
      end
    end
    out[#out + 1] = { name = name, host = grant.host, placeholder = placeholder, value = value }
  end
  return out, ""
end

--- The PEM of the certificates this process trusts: the roots
--- [`cosmic.http`] takes with no `roots` named, and those `$SSL_CERT_FILE`
--- names. Nil and why where they cannot be read.
--- @return string|nil The PEM
--- @return string Why there is none, "" otherwise
function relay.trust(): string?, string
  local roots, why = Trust.default_roots("credential")
  if roots == nil then return nil, why end
  local chosen, untold = Trust.chosen(roots, nil, "credential", 1)
  if chosen == nil then return nil, untold end
  return Trust.pem(chosen, "credential")
end

--- The addresses of `up`'s host, resolved now and once, as the system's
--- resolver gives them to this process, or `servers` (c-ares's server
--- list, for tests) where given: what the start tells its relay. A numeric
--- host is its own address. Nil and why where it does not resolve.
--- @param up Config.Upstream The upstream
--- @param servers string|nil Name servers in place of the system's
--- @return {string}|nil The addresses, numeric text
--- @return string Why there are none, "" otherwise
function relay.resolved_upstream(up: Config.Upstream, servers?: string): {string}?, string
  local bytes = Address.parse(up.host)
  if bytes ~= nil then
    return { if #bytes == 4 then table.concat(bytes, ".") else Ip.ipv6_text(bytes) end }, ""
  end
  local found, trouble = Resolv.lookup(up.host, { timeout_ns = RESOLVE_NS, servers = servers })
  if found == nil then
    return nil, "https_proxy's host " .. up.host .. " does not resolve: " .. trouble
  end
  local addresses: mut {string} = {}
  for i, answer in ipairs(found) do
    addresses[i] = answer.address
  end
  return addresses, ""
end

--- `up` with the numeric `addresses` its host resolved to, the value the
--- relay is handed.
local function completed_upstream(up: Config.Upstream, addresses: {string}): Config.Upstream
  return { host = up.host, port = up.port, authorization = up.authorization, no_proxy = up.no_proxy,
    addresses = addresses }
end

--- What the relay of the `connect` targets `connect` is told, `own` being
--- the host's own addresses, which it refuses: the targets, the system's
--- name servers, read once, here ([`Net.nameservers`]), and the upstream
--- proxy the caller's `https_proxy` names, with its addresses resolved
--- once, here. It is handed no descriptor yet. Nil and why where the name
--- servers cannot be listed, or the upstream cannot be used or does not
--- resolve.
--- @param connect {string} The policy's `connect` targets
--- @param own {string} The host's own addresses
--- @return Config.Handover|nil What the relay is told and handed
--- @return string Why the start cannot go on, "" otherwise
function relay.handover(connect: {string}, own: {string}): Config.Handover?, string
  local env: mut {string: string} = {}
  for _, name in ipairs({ "https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY" }) do
    local value = sys.getenv(name)
    if value ~= nil then env[name] = value end
  end
  local up, up_why = Config.upstream(env)
  if up == nil and up_why ~= "" then return nil, up_why end
  local servers, servers_why = Resolv.nameservers()
  if servers == nil then return nil, "the relay's name servers: " .. servers_why end
  local entries: mut {string} = {}
  for i, server in ipairs(servers) do
    entries[i] = Resolv.server_entry(server)
  end
  local config: Config.Config = { grants = connect, own_addresses = own, name_servers = entries, log = "null" }
  if up ~= nil then
    local found, found_why = relay.resolved_upstream(up)
    if found == nil then return nil, found_why end
    config.upstream = completed_upstream(up, found)
  end
  return { config = config, fds = {}, close = function() end }, ""
end

--- Binds the listening sockets of a relay on the host's loopback
--- ([`internal.cosmic.relay_start`]'s [`loopback_listeners`]) into `handover`: its config's
--- `listeners`, its descriptors from 3, and its `close`, which closes this
--- process's own hold of the port once the program is settled (its relay
--- ended with it) or its start fails; the relay holds it beside. The port,
--- or nil and why.
function relay.hold_loopback(handover: Config.Handover): integer?, string
  local loopback, trouble = relay.loopback_listeners()
  if loopback == nil then return nil, trouble end
  local sockets, port = loopback.sockets, loopback.port
  handover.config.listeners = #sockets
  for i, socket in ipairs(sockets) do
    handover.fds[2 + i] = socket:fd()
  end
  local closing_closed: boolean = false
  handover.close = function()
    if closing_closed == true then return end
    closing_closed = true
    for _, socket in ipairs(sockets) do
      local _, _ = socket:close()
    end
  end
  return port, ""
end

return relay
