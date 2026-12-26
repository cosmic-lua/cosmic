--- `cosmic wireguard up|down|status` of the tab's terminal: what the words ask of the tunnel, and what is said of it.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local String = require("cosmic.string")
local type Talk = require("cmd.cosmic.tabos.talk")
local type Tunnels = require("cmd.cosmic.tabos.tunnel")

--- What the page gives.
local record Asked
  --- The words after `wireguard`.
  words: {string}
  --- The site of the page, which the relay has to name.
  origin: string
  talk: Talk.Conversation
  --- Has the page and the cookies of a site go no further, as the next network is another's.
  leaves: function(): (true) | (nil, Failure)
  --- The text of a file of the tab, by the name that was typed.
  file: function(name: string): (string) | (nil, Failure)
end

local UP <const> = "cosmic wireguard up [FILE] [--relay=wss://…]"

--- Whether `url` is one that a page may open: `wss`, or `ws` to this machine.
local function is_relay(url: string): boolean
  if url:find("[%s?#]") ~= nil then return false end
  if url:find("^wss://[^/]") ~= nil then return true end
  local host = url:match("^ws://([^:/]+)")
  return host == "127.0.0.1" or host == "localhost"
end

--- How the tunnel stands, in words.
local function said(tunnel: Tunnels.Tunnel): string
  local s = tunnel:status()
  if not s.kept then
    return "This tab has no tunnel: `cosmic wireguard up FILE --relay=wss://…` makes one.\n"
  end
  if not s.wanted then return "The tunnel is down.\n" end
  if not s.up then
    return "The tunnel is not up" .. (if s.why ~= "" then ": " .. s.why else " yet." end) .. "\n"
  end
  local out: mut {string} = { "The tunnel is up.\nThis tab is " .. table.concat(s.addresses, ", ") .. ", by " .. s.relay .. "\n" }
  for _, peer in ipairs(s.peers) do
    out[#out + 1] = ("%s  %s  %s  %d bytes in, %d out\n  takes %s\n"):format(peer.key, peer.endpoint,
      if peer.seen_seconds ~= nil then ("last handshake %d s ago"):format(peer.seen_seconds) else "no handshake yet" end,
      peer.received_bytes, peer.sent_bytes, table.concat(peer.allowed, ", "))
  end
  return table.concat(out)
end

local function up(tunnel: Tunnels.Tunnel, asked: Asked): (string) | (nil, Failure)
  local got, bad_words = Flags.parse(asked.words, 2, { ["--relay"] = true })
  if got == nil then return nil, bad_words end
  if #got.words > 1 then return nil, Failure.new(UP) end
  local name, relay = got.words[1], got.values["--relay"]
  if relay ~= nil and not is_relay(relay) then
    return nil, Failure.new("--relay takes an address such as wss://relay.example.com/")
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
      token, over = asked.talk:ask("The relay's token: ", { hidden = true })
      if token == nil then return nil, over end
      ready, bad = tunnel:ready({ config = config, relay = relay, token = token })
      if ready == nil then return nil, bad end
    end
    asked.talk:hush(false)
  end
  local risen, why = tunnel:up({ config = config, relay = relay, token = token })
  if risen == nil then
    -- A browser tells a page nothing of why a WebSocket was refused.
    return nil, Failure.new(why.message .. "\nThe relay's own lines say why. It has to run with --origin=" .. asked.origin ..
        ", the token you gave, and the config's Endpoint.")
  end
  local text = said(tunnel)
  if tunnel:carries_all() then
    text = text .. "Its AllowedIPs take most addresses, so every site is now reached through it, and nothing goes another way while it is down. " ..
      "What goes to the companies of agents' models, what an agent's programs fetch, and `git` with a GitHub token still go by this browser. " ..
      "`cosmic wireguard down` ends that.\n"
  end
  if name ~= nil then
    text = text .. "The config is kept with this tab's keys, where no program reads it. " .. name ..
      " still holds your private key, and every program and agent here can read that: rm " .. name .. "\n"
  end
  if risen.other then
    local ok, lost = asked.leaves()
    if ok == nil then return nil, lost end
  end
  return text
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

--- Does what `asked` says with `tunnel`: what the terminal shows at the end.
function TunnelCommand.run(tunnel: Tunnels.Tunnel, asked: Asked): (string) | (nil, Failure)
  local verb, word = asked.words[1], asked.words[2]
  if verb == "up" then return up(tunnel, asked) end
  if verb == "down" and (word == nil or word == "--forget") and #asked.words <= 2 then
    local ok, why = tunnel:down(word ~= nil)
    if ok == nil then return nil, why end
    if word == nil then
      return "The tunnel is down. `cosmic wireguard up` brings it back.\n"
    end
    ok, why = asked.leaves()
    if ok == nil then return nil, why end
    return "The tunnel is down, and its config and token are erased here.\n"
  end
  if verb == "status" and word == nil then return said(tunnel) end
  return nil, Failure.new(UP .. ", down [--forget] or status")
end

return TunnelCommand
