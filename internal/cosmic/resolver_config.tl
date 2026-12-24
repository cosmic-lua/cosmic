--- What the system says of looking names up: the name servers and search domains of resolv.conf, whether the hosts file
--- or DNS answers first (nsswitch.conf), what `LOCALDOMAIN` and `RES_OPTIONS` change, and the hosts file's addresses.
--- [`internal.cosmic.resolver`] asks by it. On macOS configd writes the default resolver's servers to resolv.conf, so
--- the same files are read there.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Rand = require("cosmic.rand")
local sys = require("cosmic.sys")

local record ResolverConfig
  --- One numeric endpoint, a DNS server of [`cosmic.net.ResolveOptions.servers`]: a
  --- canonical IPv4 or IPv6 `host` (no name, no scope, no leading zeroes),
  --- a `port`, 1 to 65535, and for a link-local IPv6 server the
  --- `interface` it is reached on.
  record Endpoint
    --- The numeric address, no name.
    mut host: string
    --- The port.
    port: integer
    --- The interface a link-local IPv6 server (fe80::/10, `fe80::1` on
    --- `eth0`) is reached on, by name or index; such a server needs one,
    --- and every other server has none. [`cosmic.net.resolve`] takes 1 to 15
    --- letters, digits, `.`, `-` and `_`.
    interface?: string
  end

  --- One address a name resolves to, returned by [`cosmic.net.resolve`]: its
  --- numeric form (four decimal octets for IPv4, RFC 5952's for IPv6)
  --- and its `family`, "ipv4" or "ipv6".
  record Resolved
    address: string
    family: string
  end

  --- How names are looked up.
  record Config
    --- The servers, asked in this order; one or more.
    mut servers: {Endpoint}
    --- The domains a name may be under.
    mut domains: {string}
    --- A name of this many dots or more is asked as written before it is asked under the domains.
    mut ndots: integer
    --- How long a server has before the next is asked too.
    mut wait_ns: integer
    --- Whether the servers are asked over TCP alone.
    mut tcp: boolean
    --- Which are asked, in order: "files", the hosts file, and "dns".
    mut sources: {string}
  end
end

--- The port of a name server, where none is named.
local PORT <const> = 53

--- The most of resolv.conf or nsswitch.conf that is read.
local MOST_BYTES <const> = 1 << 20

--- The most dots `ndots` asks for, and the most seconds of `timeout`, as glibc has them.
local MOST_NDOTS <const> = 15
local MOST_SECONDS <const> = 30

--- Whether `host`, a numeric address, is an IPv6 link-local one (fe80::/10), which is reached on an interface alone.
function ResolverConfig.link_local(host: string): boolean
  local bytes = Ip.address(host)
  return bytes ~= nil and #bytes == 16 and bytes[1] == 0xfe and (assert(bytes[2]) & 0xc0) == 0x80
end

--- Whether `name` may name an interface: 1 to 15 letters, digits, `.`, `-` and `_` (a Linux interface name is at most
--- 15 bytes), or an interface's index in digits.
function ResolverConfig.interface_name(name: string): boolean
  return #name >= 1 and #name <= 15 and name:find("^[%w%.%-_]+$") ~= nil
end

--- The entry that names `server` in the relay's config: its host, in brackets when IPv6, its port and, for a link-local
--- server, its interface after a "%".
function ResolverConfig.server_entry(server: ResolverConfig.Endpoint): string
  local entry = Ip.authority(server.host, server.port)
  if server.interface ~= nil then entry = entry .. "%" .. server.interface end
  return entry
end

--- The server that `entry` names, as [`ResolverConfig.server_entry`] writes it or as resolv.conf does, an address and,
--- for a link-local one, "%" and its interface, at port 53. Nil for anything else, a link-local server with no
--- interface and another with one among them.
function ResolverConfig.nameserver_of(entry: string): ResolverConfig.Endpoint?
  local address, interface = entry:match("^([^%%]*)%%(.*)$")
  local written = address or entry
  local host, port = written, PORT
  if Ip.address(written) == nil then
    local bytes, named = Ip.endpoint(written)
    if bytes == nil or named < 1 then return nil end
    host, port = written:match("^%[(.*)%]") or written:match("^[^:]*") or "", named
  end
  if ResolverConfig.link_local(host) ~= (interface ~= nil) then return nil end
  if interface ~= nil and not ResolverConfig.interface_name(interface) then return nil end
  return { host = host, port = port, interface = interface }
end

--- The words of `text`, split at blanks.
local function words(text: string): {string}
  local out: mut {string} = {}
  for word in text:gmatch("%S+") do
    out[#out + 1] = word
  end
  return out
end

--- The domains `text` lists, none with a dot at its end, and none that is the root.
local function domains_of(text: string): {string}
  local out: mut {string} = {}
  for _, word in ipairs(words(text)) do
    local domain = (word:gsub("%.+$", ""))
    if domain ~= "" then out[#out + 1] = domain end
  end
  return out
end

--- Does what the options of `text`, resolv.conf's or `RES_OPTIONS`'s, ask of `config`. An option not known here is
--- passed over. Whether one asks for another first server each time.
local function options(config: ResolverConfig.Config, text: string): boolean
  local rotate = false
  for _, word in ipairs(words(text)) do
    local name, digits = word:match("^(%l+):(%d+)$")
    local value = if digits ~= nil and #digits < 10 then math.tointeger(tonumber(digits)) else nil end
    if name == "ndots" and value ~= nil then
      config.ndots = math.min(value, MOST_NDOTS)
    elseif name == "timeout" and value ~= nil and value > 0 then
      config.wait_ns = Clock.seconds(math.min(value, MOST_SECONDS))
    elseif word == "use-vc" then
      config.tcp = true
    elseif word == "rotate" then
      rotate = true
    end
  end
  return rotate
end

--- The sources that the `hosts` line of `text`, nsswitch.conf's, names, in its order: "files" and "dns", which
--- `resolve`, systemd's, is one of. Both, the hosts file first, where it names neither.
function ResolverConfig.sources(text: string): {string}
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local listed = line:match("^%s*hosts:([^#]*)")
    if listed ~= nil then
      local had: mut {string: boolean} = {}
      for word in listed:gmatch("%l+") do
        local source = if word == "files" or word == "dns" then word elseif word == "resolve" then "dns" else nil end
        if source ~= nil and had[source] ~= true then
          had[source] = true
          out[#out + 1] = source
        end
      end
      break
    end
  end
  if #out == 0 then return { "files", "dns" } end
  return out
end

--- What is asked where the system says nothing, or the caller says which `servers`.
function ResolverConfig.plain(servers: {ResolverConfig.Endpoint}): ResolverConfig.Config
  return { servers = servers, domains = {}, ndots = 1, wait_ns = Clock.seconds(2), tcp = false,
    sources = { "files", "dns" } }
end

--- What `text`, resolv.conf's, says. The last of its `domain` and `search` lines stands. A `nameserver` line that names
--- no server, as [`ResolverConfig.nameserver_of`] has it, is passed over. With no server left it is 127.0.0.1.
function ResolverConfig.parsed(text: string): ResolverConfig.Config
  local servers: mut {ResolverConfig.Endpoint} = {}
  local config = ResolverConfig.plain(servers)
  local rotate = false
  for line in text:gmatch("[^\n]+") do
    local key, rest = line:match("^%s*(%l+)%s+([^#;]*)")
    if key == nil or rest == nil then continue end
    if key == "nameserver" then
      local server = ResolverConfig.nameserver_of(words(rest)[1] or "")
      if server ~= nil then servers[#servers + 1] = server end
    elseif key == "domain" or key == "search" then
      config.domains = domains_of(rest)
    elseif key == "options" then
      rotate = options(config, rest) or rotate
    end
  end
  local domains = sys.getenv("LOCALDOMAIN")
  if domains ~= nil then
    config.domains = domains_of(domains)
  end
  rotate = options(config, sys.getenv("RES_OPTIONS") or "") or rotate
  if #servers == 0 then servers[1] = { host = "127.0.0.1", port = PORT } end
  if rotate and #servers > 1 then
    for _ = 1, assert(assert(Rand.entropy(1)):byte()) % #servers do
      table.insert(servers, (assert(table.remove(servers, 1))))
    end
  end
  return config
end

--- The system's configuration, `resolv_conf` in place of /etc/resolv.conf. A file that is not there says nothing. Nil
--- and why where resolv.conf cannot be read.
function ResolverConfig.system(resolv_conf?: string): (ResolverConfig.Config) | (nil, Failure)
  local text, why = Fs.read(resolv_conf or "/etc/resolv.conf", MOST_BYTES)
  if text == nil then
    if why.errno ~= sys.ENOENT and why.errno ~= sys.ENOTDIR then return nil, why end
    text = ""
  end
  local config = ResolverConfig.parsed(text)
  local switch = Fs.read("/etc/nsswitch.conf", MOST_BYTES)
  if switch ~= nil then config.sources = ResolverConfig.sources(switch) end
  return config
end

--- The addresses that `text`, a hosts file's, gives `name`, whatever the case of its letters, in the file's order and
--- each once. The name is searched for first and only its lines are read, so a file of many thousand lines, a list of
--- hosts to block, costs little.
function ResolverConfig.hosts_addresses(text: string, name: string): mut {ResolverConfig.Resolved}
  local found: mut {ResolverConfig.Resolved} = {}
  local had: mut {string: boolean} = {}
  local lower, want = text:lower(), name:lower()
  local at = 1
  while true do
    local from, to = lower:find(want, at, true)
    if from == nil or to == nil then return found end
    at = to + 1
    local before, after = lower:sub(from - 1, from - 1), lower:sub(at, at)
    if from == 1 or before:find("%s") == nil or after:find("^[^%s#]") ~= nil then continue end
    local start = from
    while start > 1 and lower:byte(start - 1) ~= 10 do start = start - 1 end
    local written = lower:sub(start, from - 1):match("^%s*([^%s#]+)[^#]*$")
    local bytes = if written ~= nil then Ip.address(written) else nil end
    if bytes ~= nil then
      local resolved = ResolverConfig.resolved(bytes)
      if had[resolved.address] ~= true then
        had[resolved.address] = true
        found[#found + 1] = resolved
      end
    end
  end
end

--- The address of 4 or 16 `bytes`, as a lookup returns it.
function ResolverConfig.resolved(bytes: {integer}): ResolverConfig.Resolved
  if #bytes == 4 then return { address = table.concat(bytes, "."), family = "ipv4" } end
  local four = Ip.unmapped(bytes)
  local address = if #four == 4 then "::ffff:" .. table.concat(four, ".") else Ip.ipv6_text(bytes) end
  return { address = address, family = "ipv6" }
end

return ResolverConfig
