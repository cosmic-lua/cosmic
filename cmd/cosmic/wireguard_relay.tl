--- `cosmic wireguard relay <endpoint>...`: serves [`cosmic.wireguard.relay`]
--- over HTTP until a signal stops it. The help page
--- ([`cmd.cosmic.help.wireguard`]) says what it does, and
--- doc/decisions/0007-wireguard-relay.md what it may never do.

local Clock = require("cosmic.clock")
local type Flags = require("cosmic.flags")
local Net = require("cosmic.net")
local ProxyLine = require("cmd.cosmic.proxy_line")
local Relay = require("cosmic.wireguard.relay")
local Server = require("cosmic.http.server")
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
  end
end

--- The most clients served at once.
local CLIENTS <const> = 64
--- The most connections: the clients', and those that have not asked for anything yet.
local CONNECTIONS <const> = 256
--- What a request may take to come, and its most bytes: it is one small GET, and a stranger who is slow with it holds
--- a connection.
local HEAD_NS <const>, HEAD_BYTES <const> = Clock.seconds(5), 8 * 1024

--- Serves the relay until a signal stops it: the exit code. `err` takes each line, and `on_ready` is given the address
--- it listens at, and the server.
function WireguardRelay.serve(plan: WireguardRelay.Plan, err: function(line: string),
                              on_ready?: function(at: Net.Address, server: Net.Server)): integer
  -- What a client or a name server wrote may be in a line.
  local function say(line: string)
    err("cosmic: wireguard: " .. bare.escape(line, { strict_utf8 = true }))
  end
  local ok, why = Server.serve{
    listeners = { plan.at.address },
    limits = { connections = CONNECTIONS, upgrades = CLIENTS, head_bytes = HEAD_BYTES, body_bytes = 1 },
    head_ns = HEAD_NS,
    handle = Relay.new({ endpoints = plan.endpoints, token = plan.token, clients = CLIENTS, origins = plan.origins,
      log = say }),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local bound = addresses[1]!
      say(("relays to %s; clients connect to ws://%s/%s"):format(table.concat(plan.endpoints, " "), plan.at.shown,
        if Net.loopback(bound.host!) then "" else ", which is not encrypted: the token crosses that network in the clear" end))
      if on_ready ~= nil then on_ready(bound, server) end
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

--- Reads `parsed`, the line after `relay`, and its token's file with `read`, and gives the plan to `start`: its exit
--- code. `refuse` takes why the line is refused and gives the exit code, and `complain` why the file is.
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
      return refuse(bare.shown(word) .. " is no host:port of a WireGuard endpoint, such as 192.0.2.1:51820")
    end
    endpoints[#endpoints + 1] = endpoint
  end
  local origins = parsed.all["--origin"] or {}
  for _, origin in ipairs(origins) do
    if origin:find("^https?://[^/%s]+$") == nil then
      return refuse("--origin takes a site as a browser names it, such as https://app.example.com, with no path")
    end
  end
  local at, astray = ProxyLine.listen(parsed.values["--listen"]!)
  if at == nil then return refuse(astray) end
  local file = parsed.values["--token-file"]
  if file == nil then
    return refuse("relay needs --token-file, so that no stranger can send packets with it: " ..
        "make one with (umask 077; cosmic rand token > relay.token)")
  end
  if file == "" then return refuse("--token-file: " .. bare.empty_file) end
  local text, why = read(file)
  if text == nil then
    complain("--token-file: " .. why)
    return bare.undone
  end
  local token = text:match("^[^\r\n]*")!
  if not Relay.is_token(token) then
    complain(("--token-file: %s: its first line is the token, at least %d letters, digits, - or _, as `cosmic rand token` prints"):format(
      file, Relay.TOKEN_LEAST))
    return bare.undone
  end
  return start({ endpoints = endpoints, token = token, origins = origins, at = at })
end

return WireguardRelay
