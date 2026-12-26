--- `cosmic wireguard up|down|status` of the tab's terminal: what the line asks of the tunnel, and what is said of it.

local Failure = require("cosmic.failure")
local String = require("cosmic.string")
local Talk = require("cmd.cosmic.tabos.talk")
local type Tunnels = require("cmd.cosmic.tabos.tunnel")
local type verb_spec = require("cmd.cosmic.verb_spec")

--- What the page gives.
local record Asked
  read: verb_spec.Read
  --- The site of the page, which the relay has to name.
  origin: string
  talk: Talk.Conversation
  --- Has the page and the cookies of a site go no further, as the next network is another's.
  leaves: function(): (true) | (nil, Failure)
  --- The text of a file of the tab, by the name that was typed.
  file: function(name: string): (string) | (nil, Failure)
end

--- Whether `url` is one that a page may open: `wss`, or `ws` to this machine.
local function is_relay(url: string): boolean
  if url:find("[%s?#]") ~= nil then return false end
  if url:find("^wss://[^/]") ~= nil then return true end
  local host = url:match("^ws://([^:/]+)")
  return host == "127.0.0.1" or host == "localhost"
end

--- The tunnel and its peers, or that it is not up.
local function said(tunnel: Tunnels.Tunnel): (string) | (nil, Failure)
  local s = tunnel:status()
  if not s.kept then
    return Talk.declined("no tunnel: `cosmic wireguard up <file> --relay wss://...` makes one")
  end
  if not s.wanted then return Talk.declined("the tunnel is down") end
  if not s.up then
    return Talk.declined("the tunnel is not up" .. (if s.why ~= "" then ": " .. s.why else " yet" end))
  end
  local out: mut {string} = { table.concat(s.addresses, ", ") .. "  " .. s.relay .. "\n" }
  for _, peer in ipairs(s.peers) do
    out[#out + 1] = ("%s  %s  %s  %d bytes in, %d out  %s\n"):format(peer.key, peer.endpoint,
      if peer.seen_seconds ~= nil then ("last handshake %d s ago"):format(peer.seen_seconds) else "no handshake" end,
      peer.received_bytes, peer.sent_bytes, table.concat(peer.allowed, ", "))
  end
  return table.concat(out)
end

local function up(tunnel: Tunnels.Tunnel, asked: Asked): (string) | (nil, Failure)
  local line = asked.read.line
  local name, relay = line.words[1], line.values["--relay"]
  if relay ~= nil and not is_relay(relay) then
    return Talk.refused("--relay takes an address such as wss://relay.example.com/")
  end
  local config: string? = nil
  if name ~= nil then
    local text, why = asked.file(name)
    if text == nil then return nil, why end
    config = text
  end
  -- What is wrong with the words and the file is told before a secret is asked for.
  local ready, bad = tunnel:ready({ config = config, relay = relay, token = if relay ~= nil then ("x"):rep(64) else nil end })
  if ready == nil then return nil, bad end
  -- The relay is asked for as any host is.
  local let, unlet = asked.talk:does("reach", { url = relay or tunnel:kept("relay") })
  if let == nil then return nil, unlet end
  local token: string? = nil
  if relay ~= nil or name ~= nil then
    asked.talk:hush(true)
    local early, over = asked.talk:offer("")
    if early == nil then return nil, over end
    if relay ~= nil then
      token, over = asked.talk:ask("Relay token: ", { hidden = true })
      if token == nil then return nil, over end
      ready, bad = tunnel:ready({ config = config, relay = relay, token = token })
      if ready == nil then return nil, bad end
    end
    asked.talk:hush(false)
  end
  local risen, why = tunnel:up({ config = config, relay = relay, token = token })
  if risen == nil then
    -- A browser tells a page nothing of why a WebSocket was refused.
    return nil, Failure.new(why.message .. "; the relay's own output says why: it needs --origin " .. asked.origin ..
        ", this token and the config's Endpoint")
  end
  if tunnel:carries_all() then
    asked.talk:warn("wireguard", "every site goes through the tunnel, until `cosmic wireguard down`")
  end
  if name ~= nil then
    asked.talk:warn("wireguard", name .. " still holds the private key, and every program here can read it: remove it")
  end
  if risen.other then
    local ok, lost = asked.leaves()
    if ok == nil then return nil, lost end
  end
  return said(tunnel)
end

local record TunnelCommand
  type Asked = Asked
end

--- What the tab calls the file `name` of a terminal whose shell is in `cwd`; "" for none of its files.
function TunnelCommand.path(name: string, cwd: string): string
  local parts: mut {string} = {}
  for part in ((if String.starts_with(name, "/") then name else cwd .. "/" .. name end)):gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return ("/" .. table.concat(parts, "/")):match("^/home/tab/(.+)$") or ""
end

--- Does what `asked` says with `tunnel`: its output.
function TunnelCommand.run(tunnel: Tunnels.Tunnel, asked: Asked): (string) | (nil, Failure)
  local command = asked.read.path[1]
  if command == "up" then return up(tunnel, asked) end
  if command == "status" then return said(tunnel) end
  local forgets = asked.read.line.set["--forget"] == true
  local ok, why = tunnel:down(forgets)
  if ok == nil then return nil, why end
  if forgets then
    ok, why = asked.leaves()
    if ok == nil then return nil, why end
  end
  return ""
end

return TunnelCommand
