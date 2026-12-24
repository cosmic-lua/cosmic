--- The reader of a WireGuard config file, as `wg-quick` takes one
--- ([`cosmic.wireguard`]'s [`Wireguard.decode`]).
---
--- A line is `Key = value`, in an `[Interface]` section or one of a
--- `[Peer]` section for each peer. The names are read in any case, as `wg`
--- reads them, and `#` starts a comment anywhere in a line.
---
--- - `[Interface]`: `PrivateKey`, `Address`, `ListenPort`, `DNS`, `MTU`.
--- - `[Peer]`: `PublicKey`, `PresharedKey`, `Endpoint`, `AllowedIPs`,
---   `PersistentKeepalive`.
---
--- Any other is refused, and `wg-quick`'s own by a message that says why:
--- `PreUp`, `PostUp`, `PreDown` and `PostDown` run commands, `Table` and
--- `FwMark` steer the kernel's routes, and `SaveConfig` writes the file. A
--- line that a program passed over would leave its owner believing that it
--- holds, such as a firewall rule in a `PostUp`.
---
--- A refusal names the line and the key at fault, and never quotes the
--- file: a private key pasted in the wrong place is in no message.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Key = require("cosmic.key")
local Packet = require("cosmic.netstack.packet")

--- A peer of a [`Config`].
local record Peer
  --- Its X25519 public key, 32 bytes.
  public: string
  --- The 32-byte key both sides mix into each handshake (`PresharedKey`),
  --- a secret; nil for none.
  psk?: string
  --- Where it is, `host:port`, an IPv6 address in brackets; nil for a peer
  --- that connects from an address not known before.
  endpoint?: string
  --- The prefixes (`10.0.0.2/32`) whose packets go to it, and from which
  --- it may send.
  allowed_ips: {string}
  --- Seconds between the empty packets that hold a NAT's mapping open; 0
  --- for none.
  keepalive_seconds: integer
end

--- What a config file says.
local record Config
  --- The tunnel's own X25519 key.
  secret: Key.Secret
  --- Its own numeric addresses, at most one of IPv4 and one of IPv6. The
  --- length of an `Address` line (`/24`) is not kept: it gives the kernel a
  --- route, and here `AllowedIPs` alone says where a packet goes.
  addresses: {string}
  --- The UDP port it takes datagrams at; nil for one the system picks.
  listen_port?: integer
  --- The numeric addresses of the name servers asked through the tunnel.
  dns: {string}
  --- The domains a name of one label is looked up under, the names among
  --- the `DNS` lines.
  search: {string}
  --- The largest packet it sends; nil for the default, 1420.
  mtu?: integer
  --- Its peers.
  peers: {Peer}
end

local record WireguardConfig
  type Config = Config
  type Peer = Peer
end

--- `wg-quick`'s keys that are refused, in lower case, and why.
local REFUSED: {string: string} = {
  preup = "PreUp runs a command",
  postup = "PostUp runs a command",
  predown = "PreDown runs a command",
  postdown = "PostDown runs a command",
  table = "Table picks a routing table of the kernel, and this tunnel changes no route",
  fwmark = "FwMark marks packets for the kernel's routes, and this tunnel changes no route",
  saveconfig = "SaveConfig writes the config file, which is only read here",
}

--- The keys of each section, in lower case, as they are written.
local INTERFACE: {string: string} = {
  privatekey = "PrivateKey", address = "Address", listenport = "ListenPort", dns = "DNS", mtu = "MTU",
}
local PEER: {string: string} = {
  publickey = "PublicKey", presharedkey = "PresharedKey", endpoint = "Endpoint", allowedips = "AllowedIPs",
  persistentkeepalive = "PersistentKeepalive",
}
--- The keys that may come more than once, each adding to the last.
local LISTS: {string: boolean} = { Address = true, DNS = true, AllowedIPs = true }

--- The longest key name a message repeats: longer text is no key, and may
--- be a secret.
local NAME_MOST <const> = 20
--- The least MTU, IPv6's, and the most that leaves room for WireGuard's
--- and the UDP datagram's own headers.
local MTU_LEAST <const> = 1280
local MTU_MOST <const> = 65535 - 80

--- One value of the file, and its line.
local record Value
  text: string
  line: integer
end

--- What a section holds.
local record Section
  --- The line it starts at.
  line: integer
  --- Each key's value, but a list's.
  values: mut {string: Value}
  --- The items of each key of [`LISTS`].
  lists: mut {string: mut {Value}}
end

--- A refusal of what the file holds at `line`.
local function refused(line: integer, why: string): Failure
  return Failure.at("wireguard: " .. why, line)
end

--- A section that starts at `line`.
local function section_at(line: integer): Section
  return { line = line, values = {}, lists = {} }
end

--- `n` as a decimal of `least` to `most`; nil where `text` is none.
local function number(text: string, least: integer, most: integer): integer?
  if text:find("^%d+$") == nil or #text > 5 then return nil end
  local n = math.tointeger(tonumber(text))
  if n == nil or n < least or n > most then return nil end
  return n
end

--- The 32 bytes `text` holds in base64; nil where it holds no key.
local function key_bytes(text: string): string?
  local bytes = if #text == 44 then Codec.unbase64(text) else nil end
  if bytes == nil or #bytes ~= 32 then return nil end
  return bytes
end

--- Whether `text` is a DNS name: labels of letters, digits, `-` and `_`.
local function is_name(text: string): boolean
  if #text > 253 then return false end
  for label in (text:gsub("%.$", "") .. "."):gmatch("([^.]*)%.") do
    if #label > 63 or label:find("^[%w_][%w_-]*$") == nil then return false end
  end
  return true
end

--- `text`, an `Endpoint`, as `host:port`; nil where it is none.
function WireguardConfig.endpoint(text: string): string?
  local bytes, port = Ip.endpoint(text)
  if bytes ~= nil then
    if port == 0 or Ip.unspecified(Ip.text(bytes)) then return nil end
    return Ip.endpoint_text(bytes, port)
  end
  local host, digits = text:match("^([^:]+):(%d+)$")
  if host == nil or number(digits!, 1, 65535) == nil or Ip.partial(host) or not is_name(host) then
    return nil
  end
  return text
end

--- The sections of `text`: `[Interface]`, and each `[Peer]` in order.
local function sections(text: string): (Section, {Section}) | (nil, Failure)
  local own: Section? = nil
  local peers: mut {Section} = {}
  local at: Section? = nil
  local names = INTERFACE
  local count = 0
  -- A byte order mark, as an editor on Windows may leave one.
  local body = text:gsub("^\xef\xbb\xbf", "")
  for raw in (body .. "\n"):gmatch("([^\n]*)\n") do
    count = count + 1
    local line = raw:gsub("#.*$", ""):match("^%s*(.-)%s*$")!
    local title = line:match("^%[%s*(%a+)%s*%]$")
    if line == "" then
      -- Nothing to read.
    elseif title ~= nil then
      local kind = title:lower()
      if kind == "interface" then
        if own ~= nil then return nil, refused(count, "a second [Interface] section") end
        own = section_at(count)
        at, names = own, INTERFACE
      elseif kind == "peer" then
        local peer = section_at(count)
        peers[#peers + 1] = peer
        at, names = peer, PEER
      else
        return nil, refused(count, "a section is [Interface] or [Peer]")
      end
    else
      local name, value = line:match("^(%a+)%s*=%s*(.*)$")
      if name == nil then
        return nil, refused(count, "a line is `Key = value`, a section or a comment")
      end
      if at == nil then
        return nil, refused(count, "a key before the first section: [Interface] starts the file")
      end
      local why = REFUSED[name:lower()]
      if why ~= nil then
        return nil, refused(count, why .. ": remove the line")
      end
      local known = names[name:lower()]
      if known == nil then
        local other = INTERFACE[name:lower()] or PEER[name:lower()]
        if other ~= nil then
          return nil, refused(count, other .. " is a key of the other kind of section")
        end
        local shown = if #name <= NAME_MOST then "no key is named " .. name else "a line starts with no key's name" end
        return nil, refused(count, shown)
      end
      if LISTS[known] == true then
        local list = at.lists[known] or {}
        at.lists[known] = list
        if value ~= "" then
          for item in (value! .. ","):gmatch("([^,]*),") do
            list[#list + 1] = { text = item:match("^%s*(.-)%s*$")!, line = count }
          end
        end
      else
        if at.values[known] ~= nil then
          return nil, refused(count, known .. " is given twice in one section")
        end
        at.values[known] = { text = value!, line = count }
      end
    end
  end
  if own == nil then return nil, Failure.new("wireguard: the config has no [Interface] section") end
  return own, peers
end

--- The peer of `s`.
local function peer_of(s: Section, secret: Key.Secret): (Peer) | (nil, Failure)
  local text = s.values["PublicKey"]
  if text == nil then return nil, refused(s.line, "a [Peer] section with no PublicKey") end
  local public = key_bytes(text.text)
  if public == nil then
    return nil, refused(text.line, "PublicKey takes 32 bytes in base64, as `wg pubkey` prints")
  end
  if public == secret.public.bytes then
    return nil, refused(text.line, "a peer's PublicKey is this config's own: it takes the other side's")
  end
  -- One of low order, such as 32 zeros, agrees on nothing with any key: no handshake can be made.
  local key = Key.public("x25519", public)
  if key == nil or secret:agree(key) == nil then
    return nil, refused(text.line, "PublicKey is no key that a handshake can be made with")
  end
  local psk: string? = nil
  local shared = s.values["PresharedKey"]
  if shared ~= nil then
    psk = key_bytes(shared.text)
    if psk == nil then
      return nil, refused(shared.line, "PresharedKey takes 32 bytes in base64, as `wg genpsk` prints")
    end
  end
  local where: string? = nil
  local given = s.values["Endpoint"]
  if given ~= nil then
    where = WireguardConfig.endpoint(given.text)
    if where == nil then
      return nil, refused(given.line, "Endpoint takes host:port, an IPv6 address in brackets")
    end
  end
  local allowed: mut {string} = {}
  for _, item in ipairs(s.lists["AllowedIPs"] or {}) do
    if Ip.prefix(item.text) == nil then
      return nil, refused(item.line, "AllowedIPs takes addresses with a length, such as 10.0.0.0/24, apart by commas")
    end
    allowed[#allowed + 1] = item.text
  end
  local keepalive = 0
  local every = s.values["PersistentKeepalive"]
  if every ~= nil and every.text:lower() ~= "off" then
    local seconds = number(every.text, 0, 65535)
    if seconds == nil then
      return nil, refused(every.line, "PersistentKeepalive takes seconds from 0 to 65535, or off")
    end
    keepalive = seconds
  end
  return { public = public, psk = psk, endpoint = where, allowed_ips = allowed, keepalive_seconds = keepalive }
end

--- The config `text` holds, as [`cosmic.wireguard`] documents it.
function WireguardConfig.decode(text: string): (Config) | (nil, Failure)
  local own, rest = sections(text)
  if own == nil then return nil, rest end
  local given = own.values["PrivateKey"]
  if given == nil then return nil, refused(own.line, "[Interface] has no PrivateKey") end
  local bytes = key_bytes(given.text)
  if bytes == nil then
    return nil, refused(given.line, "PrivateKey takes 32 bytes in base64, as `wg genkey` prints")
  end
  local secret, bad = Key.secret("x25519", bytes)
  if secret == nil then return nil, bad end

  local addresses: mut {string} = {}
  local held: mut {integer: boolean} = {}
  for _, item in ipairs(own.lists["Address"] or {}) do
    local bytes_of = if Ip.prefix(item.text) ~= nil then Ip.address((item.text:gsub("/.*$", ""))) else nil end
    if bytes_of == nil then
      return nil, refused(item.line, "Address takes addresses, such as 10.0.0.2/24, apart by commas")
    end
    local host = Ip.text(bytes_of)
    if Packet.martian(Packet.address(host)!) then
      return nil, refused(item.line, "Address takes no address that a network never carries, such as a loopback or multicast one")
    end
    local family = #Ip.unmapped(bytes_of)
    if held[family] == true then
      return nil, refused(item.line, "Address takes one IPv4 and one IPv6 address at most")
    end
    held[family] = true
    addresses[#addresses + 1] = host
  end
  if #addresses == 0 then return nil, refused(own.line, "[Interface] has no Address") end

  local port: integer? = nil
  local port_text = own.values["ListenPort"]
  if port_text ~= nil then
    port = number(port_text.text, 0, 65535)
    if port == nil then
      return nil, refused(port_text.line, "ListenPort takes a port from 0 to 65535")
    end
    if port == 0 then port = nil end
  end

  local mtu: integer? = nil
  local mtu_text = own.values["MTU"]
  if mtu_text ~= nil then
    mtu = number(mtu_text.text, MTU_LEAST, MTU_MOST)
    if mtu == nil then
      return nil, refused(mtu_text.line, ("MTU takes a number from %d to %d"):format(MTU_LEAST, MTU_MOST))
    end
  end

  local dns: mut {string} = {}
  local search: mut {string} = {}
  for _, item in ipairs(own.lists["DNS"] or {}) do
    local address = Ip.address(item.text)
    if address ~= nil then
      dns[#dns + 1] = Ip.text(address)
    elseif is_name(item.text) and not Ip.partial(item.text) then
      search[#search + 1] = item.text
    else
      return nil, refused(item.line, "DNS takes the addresses of name servers, and names to search under, apart by commas")
    end
  end

  local peers: mut {Peer} = {}
  local keys: mut {string: boolean} = {}
  --- The peer that each prefix goes to.
  local routes: mut {string: string} = {}
  for _, s in ipairs(rest) do
    local peer, why = peer_of(s, secret)
    if peer == nil then return nil, why end
    local at = s.values["PublicKey"]!.line
    if keys[peer.public] == true then
      return nil, refused(at, "two [Peer] sections have one PublicKey")
    end
    keys[peer.public] = true
    for _, item in ipairs(s.lists["AllowedIPs"] or {}) do
      local prefix = Ip.prefix(item.text)!
      local route = prefix.bytes .. string.char(prefix.bits)
      if (routes[route] or peer.public) ~= peer.public then
        return nil, refused(item.line, "AllowedIPs holds a prefix of another peer: each goes to one peer")
      end
      routes[route] = peer.public
    end
    peers[#peers + 1] = peer
  end
  return { secret = secret, addresses = addresses, listen_port = port, dns = dns, search = search, mtu = mtu, peers = peers }
end

return WireguardConfig
