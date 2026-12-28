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
local Ip = require("cosmic.net.ip")
local Resolver = require("internal.cosmic.resolver")
local ResolverConfig = require("internal.cosmic.resolver_config")
local type rules = require("cosmic.sandbox")
local rules_of = require("cosmic.sandbox")
local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local X509 = require("internal.cosmic.x509")
local Fs = require("cosmic.fs")
local Certificate = require("internal.cosmic.relay_certificate")
local type Tls = require("cosmic.tls")
local Trust = require("internal.cosmic.trust")
local StartFiles = require("internal.cosmic.start_files")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- The raw socket module, cosmic.net's too.
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

--- What a start makes for a policy with `credential` grants: the
--- certificate its relay ends the program's TLS with, and the file by which
--- the program trusts it. Closing it removes the file, unless it is kept.
local class Secured
  --- The directory made for `file`.
  dir: string
  --- Every certificate the program is to trust, as PEM.
  file: string
  --- The relay's certificate and its key.
  pair: Tls.Pair
  --- Whether the child owns `dir` now, and removes it.
  mut kept: boolean

  function __close(self)
    if not self.kept then local _, _ = Fs.remove_tree(self.dir) end
  end
end

local record relay
  type Secured = Secured

  --- The listening sockets of a relay on the host's loopback, as macOS's
  --- start makes them ([`relay.loopback_listeners`]).
  record Loopback
    --- 127.0.0.1's, then ::1's where the host has an IPv6 loopback: each
    --- owns its descriptor, which the start hands on and then closes.
    sockets: {raw_socket.Socket}
    --- The port both are at.
    port: integer
  end

  --- The file, in the directory of [`relay.trusting`], of the certificates that a program is to trust.
  TRUSTED: string
end

relay.TRUSTED = "certificates.pem"

--- The upstream's lookup's whole time.
local RESOLVE_NS <const> = Clock.seconds(5)

--- The files the relay's resolver reads, each granted to the relay's
--- process where the host has it: the hosts file alone, which
--- is read as a lookup starts. The relay is handed the name servers its
--- starter read once ([`relay.handover`]'s `name_servers`), and a lookup
--- that names its servers reads no other resolver configuration
--- (resolv.conf, nsswitch.conf or the environment's),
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
  return nil, "no port chosen by the kernel on 127.0.0.1 was also free on ::1 after " ..
    String.counted(LOOPBACK_TRIES, "try", "tries") .. ": " .. last
end

--- The bounds of a secret's length: a shorter one could be found in a reply by chance.
local SECRET_LEAST <const>, SECRET_MOST <const> = 16, 8192

--- What `value` is not, for a secret that a header carries, or "".
function relay.secret_problem(value: string): string
  if #value >= SECRET_LEAST and #value <= SECRET_MOST and value:find("[^!-~]") == nil then
    return ""
  end
  return "not " .. tostring(SECRET_LEAST) .. " to " .. tostring(SECRET_MOST) ..
    " bytes of visible ASCII with no space or newline, as a header carries it"
end

--- The secrets of `merged`'s `credential` grants, read from this process's
--- environment, each variable's with one new placeholder of the same
--- length: one for each grant, in its order. Nil and why where a variable is not set, holds what no header
--- carries, or is given to the program by another field too.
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
    local unfit = relay.secret_problem(value)
    if unfit ~= "" then return nil, about .. ": the value of " .. name .. " is " .. unfit end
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
function relay.trust(): string?, string
  local roots, why = Trust.default_roots("credential")
  if roots == nil then return nil, why end
  local chosen, untold = Trust.chosen(roots, nil, "credential", 1)
  if chosen == nil then return nil, untold end
  return Trust.pem(chosen, "credential")
end

--- The most bytes read of a file of certificates: a system's whole set is
--- a quarter of a MiB, and a program reads thousands of them slowly.
local MAX_CERTIFICATES <const> = 2 << 20

--- Each certificate, as PEM, of the file at `path`; none where it is no
--- file, and nothing else of it. A program held before may have written
--- the file: a pipe or a device there is not read, and a block that is no
--- certificate is left out, since one would make OpenSSL refuse them all.
local function certificates_in(path: string): {string}
  local found: mut {string} = {}
  local real, _ = sys.realpath(path)
  local above, name = (real or ""):match("^(.*/)([^/]+)$")
  if above == nil or name == nil then return found end
  local dir, _ = Fs.dir(above)
  if dir == nil then return found end
  local text, _ = dir:read(name, MAX_CERTIFICATES)
  dir:close()
  for body in (text or ""):gmatch("%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-([%w+/=%s]+)%-%-%-%-%-END CERTIFICATE%-%-%-%-%-") do
    local der, _ = Codec.unbase64((body:gsub("%s", "")))
    if der ~= nil then
      local readable, _ = X509.check_certificate(der)
      if readable then found[#found + 1] = Der.pem("CERTIFICATE", der) end
    end
  end
  return found
end

--- A certificate for the hosts of `policy`'s `credential` grants, and the
--- file that has a program trust it: beside it, each root this program
--- carries, what `$SSL_CERT_FILE` names, and the certificates (nothing else)
--- of the file that each other of [`Certificate.VARIABLES`] names, where the
--- policy passes that on: the program's other hosts are trusted by them.
--- Every user may read the file, as a root caller's program runs as one of
--- its own; it holds no key. Nil and "" for a policy with no such grant,
--- and nil and why where it cannot be made.
function relay.secured(policy: rules.Policy): relay.Secured?, string
  local hosts: mut {string} = {}
  local listed: mut {string: boolean} = {}
  for _, grant in ipairs(rules_of.credentials(policy)) do
    if listed[grant.host] ~= true then
      listed[grant.host] = true
      hosts[#hosts + 1] = grant.host
    end
  end
  if #hosts == 0 then return nil, "" end
  local made, unmade = Certificate.make(hosts)
  if made == nil then return nil, unmade.message end
  local dir, untrusted = relay.trusting(made.authority, rules_of.env(policy))
  if dir == nil then return nil, untrusted end
  local secured: Secured = { dir = dir, file = dir .. "/" .. relay.TRUSTED, pair = made.pair, kept = false }
  return secured, ""
end

--- Makes a directory whose file [`relay.TRUSTED`] has a program trust `authority`, a PEM, beside what [`relay.secured`] says
--- of the variables `names`. Nil and why where it cannot be made.
function relay.trusting(authority: string, names: {string}): string?, string
  local roots, why = Trust.pem(Trust.everything(), "credential")
  if roots == nil then return nil, why end
  local parts: mut {string} = { roots }
  local held: mut {string: boolean} = {}
  for _, name in ipairs(names) do
    for _, variable in ipairs(Certificate.VARIABLES) do
      local named = if name == variable and name ~= "SSL_CERT_FILE" then sys.getenv(name) else nil end
      if named ~= nil then
        for _, one in ipairs(certificates_in(named)) do
          if held[one] ~= true then
            held[one] = true
            parts[#parts + 1] = one
          end
        end
      end
    end
  end
  local dir, no_dir = StartFiles.mkdtemp("cosmic-trust-")
  if dir == nil then return nil, "credential: " .. tostring(no_dir) end
  local function refused(trouble: string): nil, string
    local _, _ = Fs.remove_tree(dir)
    return nil, "credential: " .. trouble
  end
  local file = dir .. "/" .. relay.TRUSTED
  local written, unwritten = Fs.write(file, table.concat(parts) .. authority)
  if written == nil then return refused(tostring(unwritten)) end
  for path, mode in pairs({ [file] = 0x1a4, [dir] = 0x1ed }) do
    local shared, unshared = sys.chmod(path, mode)
    if not shared then return refused(path .. ": " .. unshared) end
  end
  return dir, ""
end

--- The addresses of `up`'s host, resolved now and once, as the system's
--- resolver gives them to this process, or `servers`
--- (for tests) where given: what the start tells its relay. A numeric
--- host is its own address. Nil and why where it does not resolve. Returns
--- the addresses, numeric text, or nil and why there are none, ""
--- otherwise.
function relay.resolved_upstream(up: Config.Upstream, servers?: {ResolverConfig.Endpoint}): {string}?, string
  local bytes = Address.parse(up.host)
  if bytes ~= nil then
    return { if #bytes == 4 then table.concat(bytes, ".") else Ip.ipv6_text(bytes) end }, ""
  end
  local found, trouble = Resolver.addresses(up.host, { timeout_ns = RESOLVE_NS, servers = servers })
  if found == nil then
    return nil, "https_proxy's host " .. up.host .. " does not resolve: " .. tostring(trouble)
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
--- resolve. Returns what the relay is told and handed, or nil and why the
--- start cannot go on, "" otherwise.
function relay.handover(connect: {string}, own: {string}): Config.Handover?, string
  local env: mut {string: string} = {}
  for _, name in ipairs({ "https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY" }) do
    local value = sys.getenv(name)
    if value ~= nil then env[name] = value end
  end
  local up, up_why = Config.upstream(env)
  if up == nil and up_why ~= "" then return nil, up_why end
  local servers, servers_why = Resolver.nameservers()
  if servers == nil then return nil, "the relay's name servers: " .. tostring(servers_why) end
  local entries: mut {string} = {}
  for i, server in ipairs(servers) do
    entries[i] = ResolverConfig.server_entry(server)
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
