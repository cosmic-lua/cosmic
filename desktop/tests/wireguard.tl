-- The far end of wireguard.cjs: a WireGuard peer at UDP port 51899 of the loopback, whose 10.77.0.1 answers http at 80
-- and names at 53, and greets whoever connects at 81. It writes home.conf and full.conf, the configs of this tab's end, in DIR.
local Codec = require("cosmic.codec")
local Dns = require("cosmic.dns")
local Fs = require("cosmic.fs")
local HttpServer = require("cosmic.http.server")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local Wireguard = require("cosmic.wireguard")

local dir = assert(arg[1], "wireguard.tl DIR")
local a, b = Key.generate("x25519"), Key.generate("x25519")
local function text_of(bytes: string): string return Codec.base64(bytes) end

--- The tab's config, whose tunnel takes `allowed`.
local function config(allowed: string): string
  return "[Interface]\nPrivateKey = " .. text_of(a.secret) .. "\nAddress = 10.77.0.2/32\nDNS = 10.77.0.1, home.test\n\n[Peer]\nPublicKey = " ..
    text_of(b.public.bytes) .. "\nEndpoint = 127.0.0.1:51899\nAllowedIPs = " .. allowed .. "\nPersistentKeepalive = 25\n"
end
for name, allowed in pairs({ home = "10.77.0.0/24", full = "0.0.0.0/1, 128.0.0.0/1, ::/0" }) do
  assert(Fs.write(dir .. "/" .. name .. ".conf", config(allowed)))
end

local known: {string: string} = { ["nas.home.test"] = "10.77.0.1", ["public.example.com"] = "10.77.0.1", ["elsewhere.example.com"] = "192.0.2.7" }
local tunnel <close> = assert(Wireguard.new(assert(Wireguard.decode("[Interface]\nPrivateKey = " .. text_of(b.secret) ..
    "\nAddress = 10.77.0.1/32\nListenPort = 51899\n\n[Peer]\nPublicKey = " .. text_of(a.public.bytes) .. "\nAllowedIPs = 10.77.0.2/32\n"))))
local port, greets = assert(tunnel:datagram(53)), assert(tunnel:listen(81))

--- Answers what comes at the port of names.
local function answer()
  while true do
    local asked = assert(port:receive())
    local query = assert(Dns.decode(asked.data))
    local question = query.questions[1]!
    local address = if question.type == Dns.A then known[question.name] else nil end
    print("asked", question.name)
    local answers: {Dns.Record} = if address ~= nil then {
      { name = question.name, type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 1, address = address },
    } else {} end
    assert(port:send(assert(Dns.encode({ ...Dns.reply(query), rcode = if known[question.name] ~= nil then 0 else 3 end, answers = answers })),
      asked.address))
  end
end

--- Speaks first, waits for a line, and says it once more.
local function greet()
  while true do
    local conn <close> = assert(greets:accept())
    assert(conn:write("welcome\n"))
    local line, _ = conn:read()
    assert(conn:write("you said " .. (if line is string then line else "nothing\n" end)))
  end
end

assert(HttpServer.serve({
  listeners = {},
  on_ready = function()
    assert(tunnel:up())
    Poll.spawn(answer)
    Poll.spawn(greet)
  end,
  listening = { assert(tunnel:listen(80)) },
  handle = function(req: HttpServer.Request): HttpServer.Reply
    print("served", req.path)
    if req.path == "/large" then
      return { status = 200, body = string.rep("0123456789abcdef", 65536 * 4) }
    end
    if req.path == "/away" then
      return { status = 302, headers = { location = "http://10.77.0.1/moved" }, body = "" }
    end
    return { status = 200, headers = { ["content-type"] = "text/html" }, body = "<title>nas</title><p>hello from the far side, at " .. req.path .. "</p>" }
  end,
}))
