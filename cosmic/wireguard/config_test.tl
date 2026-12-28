--- What [`Wireguard.decode`] takes of a config file, and how it refuses the
--- rest: at a line, by the key's name, and with nothing of the file quoted.

local Codec = require("cosmic.codec")
local Key = require("cosmic.key")
local Wireguard = require("cosmic.wireguard")

local OWN <const> = string.rep("\1", 32)
local PEER <const> = string.rep("\2", 31) .. "\3"
local OTHER <const> = string.rep("\4", 31) .. "\5"
local PSK <const> = string.rep("\6", 32)
local OWN_TEXT <const> = Codec.base64(OWN)
local PEER_TEXT <const> = Codec.base64(PEER)
local PSK_TEXT <const> = Codec.base64(PSK)
local HEAD <const> = "[Interface]\nPrivateKey = " .. OWN_TEXT .. "\nAddress = 10.0.0.2/24\n"
local PEER_HEAD <const> = "[Peer]\nPublicKey = " .. PEER_TEXT .. "\n"

local function test_a_whole_config_is_read()
  local config = assert(Wireguard.decode(table.concat({
    "# a tunnel home", "[interface]", "privatekey=" .. OWN_TEXT .. " # ours", "ADDRESS = 10.0.0.2/24, fd00::2/64",
    "ListenPort = 51820", "DNS = 10.0.0.1, home.example", "DNS = fd00::1", "MTU = 1380", "",
    "[Peer]", "PublicKey = " .. PEER_TEXT, "PresharedKey = " .. PSK_TEXT, "Endpoint = vpn.example.com:51820",
    "AllowedIPs = 10.0.0.0/24", "AllowedIPs = fd00::/64,192.168.1.7", "PersistentKeepalive = 25", "",
    "[Peer]", "PublicKey = " .. Codec.base64(OTHER), "Endpoint = [2001:DB8::1]:7", "PersistentKeepalive = off", "AllowedIPs =",
  }, "\r\n")))
  assert(config.secret.public.bytes == Key.secret("x25519", OWN)!.public.bytes)
  assert(table.concat(config.addresses, " ") == "10.0.0.2 fd00::2")
  assert(config.listen_port == 51820 and config.mtu == 1380)
  assert(table.concat(config.dns, " ") == "10.0.0.1 fd00::1" and table.concat(config.search, " ") == "home.example")
  assert(#config.peers == 2)
  local first, second = config.peers[1]!, config.peers[2]!
  assert(first.public == PEER and first.psk == PSK and first.endpoint == "vpn.example.com:51820")
  assert(table.concat(first.allowed_ips, " ") == "10.0.0.0/24 fd00::/64 192.168.1.7" and first.keepalive_seconds == 25)
  assert(second.public == OTHER and second.psk == nil and second.endpoint == "[2001:db8::1]:7")
  assert(#second.allowed_ips == 0 and second.keepalive_seconds == 0)
end

--- Each text refused, the line named and words of the message.
local function test_a_refusal_names_the_line_and_the_key()
  local cases: {{string | integer}} = {
    { "", 0, "no [Interface] section" },
    { "PrivateKey = x", 1, "before the first section" },
    { "[Interface]\nAddress = 10.0.0.2", 1, "no PrivateKey" },
    { "[Interface]\nPrivateKey = " .. OWN_TEXT, 1, "no Address" },
    { "[Interface]\nPrivateKey = short", 2, "PrivateKey takes 32 bytes" },
    { HEAD .. "[Interface]", 4, "second [Interface]" },
    { HEAD .. "[Other]", 4, "[Interface] or [Peer]" },
    { HEAD .. "what is this", 4, "Key = value" },
    { HEAD .. "Address = 10.0.0.3", 4, "one IPv4 and one IPv6" },
    { HEAD .. "Address = 10.0.0.3/33", 4, "Address takes" },
    { HEAD .. "Address = fd00::2,", 4, "Address takes" },
    { HEAD .. "ListenPort = 65536", 4, "ListenPort takes" },
    { HEAD .. "ListenPort = 1\nListenPort = 2", 5, "given twice" },
    { HEAD .. "MTU = 1279", 4, "MTU takes a number from 1280" },
    { HEAD .. "DNS = 10.0.0", 4, "DNS takes" },
    { HEAD .. "Endpoint = 192.0.2.1:1", 4, "Endpoint is a key of the other kind of section" },
    { HEAD .. "Colour = red", 4, "no key is named Colour" },
    { HEAD .. "[Peer]\nAllowedIPs = 10.0.0.1", 4, "no PublicKey" },
    { HEAD .. "[Peer]\nPublicKey = AAAA", 5, "PublicKey takes 32 bytes" },
    { HEAD .. "[Peer]\nPublicKey = " .. Codec.base64(Key.secret("x25519", OWN)!.public.bytes), 5, "this config's own" },
    { HEAD .. "[Peer]\nPublicKey = " .. Codec.base64(("\0"):rep(32)), 5, "not valid for a handshake" },
    { (HEAD:gsub("10.0.0.2", "127.0.0.1")), 3, "a network never carries" },
    { (HEAD:gsub("10.0.0.2", "224.0.0.1")), 3, "a network never carries" },
    { HEAD .. "Address = ::", 4, "a network never carries" },
    { HEAD .. "Address = ::5", 4, "a network never carries" },
    { (HEAD:gsub("10.0.0.2/24", "::ffff:224.0.0.1")), 3, "a network never carries" },
    { HEAD .. "Address = ff02::1", 4, "a network never carries" },
    { HEAD .. PEER_HEAD .. PEER_HEAD, 7, "the same PublicKey" },
    { HEAD .. PEER_HEAD .. "PresharedKey = none", 6, "PresharedKey takes 32 bytes" },
    { HEAD .. PEER_HEAD .. "Endpoint = vpn.example.com", 6, "Endpoint takes host:port" },
    { HEAD .. PEER_HEAD .. "Endpoint = 192.0.2.1:0", 6, "Endpoint takes host:port" },
    { HEAD .. PEER_HEAD .. "Endpoint = 0.0.0.0:51820", 6, "Endpoint takes host:port" },
    { HEAD .. PEER_HEAD .. "Endpoint = 2001:db8::1:51820", 6, "Endpoint takes host:port" },
    { HEAD .. PEER_HEAD .. "Endpoint = a b:51820", 6, "Endpoint takes host:port" },
    { HEAD .. PEER_HEAD .. "AllowedIPs = 10.0.0.1\nAllowedIPs = everything", 7, "AllowedIPs takes" },
    { HEAD .. PEER_HEAD .. "PersistentKeepalive = 65536", 6, "PersistentKeepalive takes" },
    { HEAD .. PEER_HEAD .. "AllowedIPs = 10.1.0.0/16\n[Peer]\nPublicKey = " .. Codec.base64(OTHER) ..
        "\nAllowedIPs = 10.1.2.3/16", 9, "a prefix of another peer" },
  }
  for _, case in ipairs(cases) do
    local text, line, words = tostring(case[1]), case[2], tostring(case[3])
    local config, why = Wireguard.decode(text)
    assert(config == nil, "taken: " .. text)
    assert(why.message:find(words, 1, true) ~= nil, text .. ": " .. why.message)
    assert((why.line or 0) == line, text .. ": line " .. tostring(why.line))
  end
end

local function test_what_acts_on_the_machine_is_refused_with_why()
  local cases: {string: string} = {
    PreUp = "runs a command", PostUp = "runs a command", PreDown = "runs a command", postdown = "runs a command",
    Table = "changes no route", FwMark = "changes no route", SaveConfig = "only read here",
  }
  for name, words in pairs(cases) do
    local config, why = Wireguard.decode(HEAD .. name .. " = off")
    assert(config == nil and why.line == 4)
    assert(why.message:find(words, 1, true) ~= nil and why.message:find("remove the line", 1, true) ~= nil, why.message)
  end
end

--- A key in every wrong place: none is in the message.
local function test_a_refusal_never_quotes_a_key()
  local secret = "kEyKEYkeyKeyKEYkeyKeyKEYkeyKeyKEYkeyKeyKEY0="
  assert(#secret == 44)
  local places: {string} = {
    secret, "[" .. secret .. "]", "[Interface]\n" .. secret, "[Interface]\n" .. secret .. " = 1", "[Interface]\nKey " .. secret,
    "[Interface]\nPrivateKey = " .. secret .. "x", "[Interface]\nPrivateKey " .. secret, "[Interface]\nPrvateKey = " .. secret,
    "[Interface]\nPrivateKey = " .. secret .. "\nPrivateKey = " .. secret, "[Interface]\nPrivateKey = " .. secret,
    "[Interface]\nPostUp = wg set wg0 private-key " .. secret, HEAD .. "Address = " .. secret, HEAD .. "ListenPort = " .. secret,
    HEAD .. "MTU = " .. secret, HEAD .. "DNS = " .. secret, HEAD .. "[Peer]\nPublicKey = x" .. secret,
    HEAD .. PEER_HEAD .. "PresharedKey = x" .. secret, HEAD .. PEER_HEAD .. "Endpoint = " .. secret,
    HEAD .. PEER_HEAD .. "AllowedIPs = " .. secret, HEAD .. PEER_HEAD .. "PersistentKeepalive = " .. secret,
  }
  for _, text in ipairs(places) do
    local config, why = Wireguard.decode(text)
    assert(config == nil, "taken: " .. text)
    assert(tostring(why):find(secret:sub(1, 12), 1, true) == nil, tostring(why))
  end
  assert(tostring(Wireguard.decode(HEAD)!.secret):find(OWN_TEXT, 1, true) == nil)
end
