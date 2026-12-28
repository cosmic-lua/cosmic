--- `cosmic wireguard relay <endpoint>...` serves [`cosmic.wireguard.relay`] over HTTP until a signal stops it. The
--- help page ([`cmd.cosmic.help.wireguard`]) says what it does, and doc/decisions/0007-wireguard-relay.md says what
--- it may never do.

local Acme = require("cosmic.acme")
local Clock = require("cosmic.clock")
local type Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ProxyLine = require("cmd.cosmic.proxy_line")
local Relay = require("cosmic.wireguard.relay")
local Server = require("cosmic.http.server")
local Url = require("cosmic.url")
local bare = require("internal.build.bare")

local record WireguardRelay
  --- What a checked command line asks for.
  record Plan
    --- The endpoints served, as [`Relay.endpoint`] gives them.
    endpoints: {string}
    --- What each client gives.
    token: string
    --- The origins whose pages may connect.
    origins: {string}
    --- Where the relay listens.
    at: ProxyLine.At
    --- Its certificate; nil to serve in the clear.
    public?: Public
  end
  --- A relay with a certificate of its own.
  record Public
    --- The name the certificate is for.
    domain: string
    --- What gets and renews the certificate.
    auto: Acme.Auto
    --- Where the CA's check comes, in the clear.
    check: Net.Address
  end
end

--- The most clients served at once.
local CLIENTS <const> = 64
--- The most connections: the clients', and those that have not asked for anything yet.
local CONNECTIONS <const> = 256
--- Time and byte limits for an incoming request. It is one small GET, and a slow stranger holds a connection open.
local HEAD_NS <const>, HEAD_BYTES <const> = Clock.seconds(5), 8 * 1024

--- The port of `https://` and `wss://` URLs, and the one where a CA checks a name.
local HTTPS <const>, CHECK <const> = 443, 80

--- Serves the relay until a signal stops it and returns the exit code. `err` receives each line. Calls `on_ready`
--- with the listening address, the server, and the address where the CA's check arrives.
function WireguardRelay.serve(plan: WireguardRelay.Plan, err: function(line: string),
                              on_ready?: function(at: Net.Address, server: Net.Server, check?: Net.Address)): integer
  -- A line may contain text from a client or a name server.
  local function say(line: string)
    err("cosmic: wireguard: " .. bare.escape(line, { strict_utf8 = true }))
  end
  local public = plan.public
  local relay = Relay.new({ endpoints = plan.endpoints, token = plan.token, clients = CLIENTS, origins = plan.origins,
    log = say })
  local ok, why = Server.serve{
    listeners = { plan.at.address },
    clear = if public ~= nil then { public.check } else nil end,
    tls = if public ~= nil then public.auto.certs else nil end,
    limits = { connections = CONNECTIONS, upgrades = CLIENTS, head_bytes = HEAD_BYTES, body_bytes = 1 },
    head_ns = HEAD_NS,
    -- In the clear, the server handles only the CA's check and never calls the relay, so it accepts no token there.
    handle = if public ~= nil then public.auto:handler(relay) else relay end,
    on_listen = function(_: {Net.Address}, _: Net.Server)
      if public ~= nil then
        say("loads the certificate of " .. public.domain .. "; requests a new one and verifies it on port 80 if none is stored")
      end
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local bound = addresses[1]!
      local url: string
      if public ~= nil then
        url = "wss://" .. public.domain .. (if plan.at.address.port == HTTPS then "" else ":" .. tostring(bound.port!) end) .. "/"
      elseif Net.loopback(bound.host!) then
        url = "ws://" .. plan.at.shown .. "/"
      else
        url = "ws://" .. plan.at.shown .. "/, which is not encrypted: the token crosses that network in the clear"
      end
      say("relays to " .. table.concat(plan.endpoints, " ") .. "; clients connect to " .. url)
      if on_ready ~= nil then on_ready(bound, server, addresses[2]) end
    end,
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

--- Returns whether `name` has the form of a DNS name that a CA certifies: dot-separated labels, not an address.
local function is_domain(name: string): boolean
  if #name > 253 or name:find("%.%d+$") ~= nil then return false end
  local labels = 0
  for label in (name .. "."):gmatch("([^.]*)%.") do
    if #label > 63 or label:find("^%w[%w-]*$") == nil or label:sub(-1) == "-" then return false end
    labels = labels + 1
  end
  return labels > 1
end

--- Returns the domain `parsed` requests a certificate for (or nil if none) and the refusal reason (or "" if valid).
--- `at` is where the relay listens.
local function domain_of(parsed: Flags.Parsed, at: ProxyLine.At): string?, string
  local given, directory, agreed = parsed.values["--domain"], parsed.values["--directory"], parsed.set["--agree-tos"] == true
  local state = parsed.values["--state"]
  if given == nil then
    if directory ~= nil or state ~= nil or agreed then
      return nil, "--agree-tos, --directory and --state are for the certificate of a --domain"
    end
    return nil, ""
  end
  if not is_domain(given) then
    return nil, "--domain takes this machine's public name, such as relay.example.com"
  end
  if directory ~= nil then
    local url, _ = Url.parse(directory)
    if url == nil or url.scheme ~= "https" then return nil, "--directory takes an https URL" end
    -- The relay serves any stored certificate regardless of who signed it.
    if state == nil then
      return nil, "--directory needs --state, a directory of its own, so that a trial's certificate is not served later"
    end
  end
  if not agreed then
    return nil, "--domain asks a certificate authority for a certificate: accept its terms of service with --agree-tos" ..
      (if directory == nil then " (Let's Encrypt's are at https://letsencrypt.org/repository/)" else "" end)
  end
  if at.address.port == CHECK then
    return nil, "--listen: port 80 is where the certificate authority checks the name"
  end
  if state == "" then return nil, "--state takes a directory" end
  return given:lower(), ""
end

--- Returns the certificate config for `domain` from `parsed`, or nil and the reason if no state directory is
--- available.
local function public_of(parsed: Flags.Parsed, domain: string, at: ProxyLine.At): WireguardRelay.Public?, string
  local dir = parsed.values["--state"]
  if dir == nil then
    local base, why = Fs.data_dir("cosmic")
    if base == nil then
      return nil, "no default state directory (" .. tostring(why) .. "); give --state"
    end
    dir = base .. "/wireguard-relay/" .. domain
  end
  return {
    domain = domain, check = Net.tcp(at.address.host!, CHECK),
    -- Let's Encrypt offers no post-quantum key exchange. Everything sent to it is public: the name and signatures.
    auto = Acme.auto({ names = { domain }, dir = dir, terms_agreed = true, directory = parsed.values["--directory"],
      classical = true }),
  }, ""
end

--- Reads `parsed` (the line after `relay`) and its token file with `read`, passes the plan to `start`, and returns
--- `start`'s exit code. Calls `refuse` with the reason if the line is refused and returns its exit code, or calls
--- `complain` with the reason if the file is refused.
function WireguardRelay.run(parsed: Flags.Parsed, read: function(path: string): (string?, string),
                            start: function(plan: WireguardRelay.Plan): integer, refuse: function(why: string): integer,
                            complain: function(line: string)): integer
  if #parsed.words == 0 then
    return refuse("relay takes the endpoints it may send to, host:port each")
  end
  local endpoints: mut {string} = {}
  for _, word in ipairs(parsed.words) do
    local endpoint = Relay.endpoint(word)
    if endpoint == nil then
      return refuse(bare.shown(word) .. " is not a WireGuard endpoint host:port, such as 192.0.2.1:51820")
    end
    endpoints[#endpoints + 1] = endpoint
  end
  local origins = parsed.all["--origin"] or {}
  for _, origin in ipairs(origins) do
    if origin:find("^https?://[^/%s]+$") == nil then
      return refuse("--origin takes a site as a browser names it, such as https://app.example.com, with no path")
    end
  end
  local at, astray = ProxyLine.listen(parsed.values["--listen"] or
      (if parsed.values["--domain"] ~= nil then "0.0.0.0:443" else "127.0.0.1:1081" end))
  if at == nil then return refuse(astray) end
  local domain, unfit = domain_of(parsed, at)
  if unfit ~= "" then return refuse(unfit) end
  local file = parsed.values["--token-file"]
  if file == nil then
    return refuse("relay needs --token-file, so that no stranger can send packets with it: " ..
        "make one with (umask 077; cosmic -e 'print(Codec.base64url(Rand.entropy(32)!))' > relay.token)")
  end
  if file == "" then return refuse("--token-file: " .. bare.empty_file) end
  local text, why = read(file)
  if text == nil then
    complain("--token-file: " .. why)
    return bare.undone
  end
  local token = text:match("^[^\r\n]*")!
  if not Relay.is_token(token) then
    complain(("--token-file: %s: its first line is the token, at least %d letters, digits, - or _, as base64url writes"):format(
      file, Relay.TOKEN_LEAST))
    return bare.undone
  end
  local public: WireguardRelay.Public? = nil
  if domain ~= nil then
    local opened, no_state = public_of(parsed, domain, at)
    if opened == nil then
      complain(no_state)
      return bare.undone
    end
    public = opened
  end
  return start({ endpoints = endpoints, token = token, origins = origins, at = at, public = public })
end

return WireguardRelay
