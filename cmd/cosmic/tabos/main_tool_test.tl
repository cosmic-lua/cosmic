--- Holds [`cmd.cosmic.tabos.main`] whole, over its standard streams in place of the page's: which way a host goes, that a
--- connection goes that way or nowhere, and what `forget` leaves. It starts this program, so it needs `tool`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Carry = require("cmd.cosmic.tabos.carry")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What the tab's node answers to each of `asks`, whose store is in `dir`: its value as JSON, or its error.
local function answers(dir: string, asks: {{string: Json.Value}}): {string}
  local lines: mut {string} = {}
  for i, ask in ipairs(asks) do
    local line: mut {string: Json.Value} = { id = i }
    for name, value in pairs(ask) do
      line[name] = value
    end
    lines[i] = assert(Json.encode(line)) .. "\n"
  end
  local started = Test.cosmic({ "desktop", "--node" },
    { env = { TAB_DATA = dir }, input = table.concat(lines), stdout = "stream", timeout_ns = Clock.seconds(60) })
  local child <close> = assert(Child.start(started.argv, started.options))
  -- They come in the order they are done, and one that tries to bring a tunnel up does not end by itself.
  local got: mut {integer: string} = {}
  local left = #asks
  for line in Stream.lines(child.stdout_stream!):each() do
    local said = assert(Json.decode_object(line))
    local id, value = said["id"], said["value"]
    if not (id is integer) then continue end
    got[id] = if value ~= nil then assert(Json.encode(value)) else Json.string_of(said["error"]) or "" end
    left = left - 1
    if left == 0 then break end
  end
  local out: mut {string} = {}
  for i in ipairs(asks) do
    out[i] = assert(got[i], "no answer")
  end
  return out
end

--- What `asks` for the ways to `host` and for a connection there answer, for the person, an agent and `git`.
local function led(dir: string, host: string, port: integer, by?: string): string, string
  local ask: mut {string: Json.Value} = { host = host, port = port }
  if by ~= nil then ask[by] = true end
  local way: mut {string: Json.Value} = { ["do"] = "way" }
  local dial: mut {string: Json.Value} = { ["do"] = "dial" }
  for name, value in pairs(ask) do
    way[name], dial[name] = value, value
  end
  local got = answers(dir, { way, dial })
  return got[1]!, got[2]!
end

local HTTPS_ALONE <const> = "a web page reaches the public by https alone"

local function test_a_connection_goes_the_way_that_is_said_or_nowhere(tmp: string)
  local keys = assert(Home.open(tmp))
  assert(keys:write("secret.github", "a sign-in"))
  local function config(allowed: string): string
    return "[Interface]\nPrivateKey = " .. Codec.base64(Key.generate("x25519").secret) .. "\nAddress = 10.77.0.2/32\nDNS = 10.77.0.1, home.test\n\n" ..
      "[Peer]\nPublicKey = " .. Codec.base64(Key.generate("x25519").public.bytes) .. "\nEndpoint = 127.0.0.1:9\nAllowedIPs = " .. allowed .. "\n"
  end
  -- A tunnel for everything, which is not up: what goes to it says so, and nothing else goes there.
  assert(keys:write_all({ ["wireguard.config"] = config("0.0.0.0/0"), ["wireguard.on"] = "yes" }))
  local way, dialed = led(tmp, "example.com", 80)
  assert(way == '{"way":"node"}' and dialed:find("carries this site, and it is not up", 1, true) ~= nil, way .. dialed)
  for _, one in ipairs({ { "example.com", "agent" }, { "api.anthropic.com", "agent" }, { "api.anthropic.com", "none" }, { "api.github.com", "git" } }) do
    way, dialed = led(tmp, one[1]!, 80, one[2]!)
    assert(way == '{"way":"browser"}' and dialed:find(HTTPS_ALONE, 1, true) ~= nil, one[1]! .. ": " .. way .. dialed)
  end
  -- No program signs in to GitHub by the desktop's own way there.
  way, dialed = led(tmp, "cosmic-sign-in.cosmic-as.workers.dev", 443)
  assert(way:find("is for the desktop alone", 1, true) ~= nil and dialed:find("is for the desktop alone", 1, true) ~= nil, way .. dialed)
  -- What the tunnel's config names is its own, for an agent too, which the person is asked about first.
  way, dialed = led(tmp, "nas.home.test", 80, "agent")
  assert(way == '{"way":"node"}' and dialed:find("it is not up", 1, true) ~= nil, way .. dialed)
  -- With an exit node, an agent's public hosts still go by the browser.
  assert(keys:write_all({ ["wireguard.on"] = "", ["tab.control"] = "https://control.example", ["tab.down"] = "yes", ["tab.exit"] = "gopeer",
    ["secret.suffix"] = "tail1.ts.net" }))
  way, dialed = led(tmp, "example.com", 80, "agent")
  assert(way == '{"way":"browser"}' and dialed:find(HTTPS_ALONE, 1, true) ~= nil, way .. dialed)
  way = led(tmp, "nas.tail1.ts.net", 80, "agent")
  assert(way == '{"way":"node"}', way)
  -- The person's go nowhere while the node is not up, and by the browser once the tab has left the tailnet.
  way = led(tmp, "example.com", 80)
  assert(way == '{"way":"browser"}', way)
  assert(keys:write("tab.down", ""))
  way, dialed = led(tmp, "example.com", 80)
  assert(way == '{"way":"node"}' and dialed:find("whose exit node gopeer carries every site", 1, true) ~= nil, way .. dialed)
  way = led(tmp, "example.com", 80, "agent")
  assert(way == '{"way":"browser"}', way)
end

local function test_to_forget_the_node_keeps_what_is_the_persons(tmp: string)
  local keys = assert(Home.open(tmp))
  assert(keys:write_all({ ["secret.openrouter"] = "a key", ["wireguard.config"] = "a tunnel", ["tab.control"] = "https://control.example", ["tab.name"] = "cosmic" }))
  assert(keys:forget())
  assert(keys:read("secret.openrouter") == "a key" and keys:read("wireguard.config") == "a tunnel")
  assert(keys:read("tab.control") == false and keys:read("tab.name") == false)
end

local function test_a_desktop_opens_only_where_none_is(tmp: string)
  local from, to = tmp .. "/from", tmp .. "/to"
  for _, dir in ipairs({ from, to }) do
    assert(Fs.mkdirs(dir))
  end
  assert(assert(Home.open(from)):write("secret.openrouter", "a key"))
  local key = assert(Carry.key())
  local sealed = assert(Carry.sealed(from, tmp, key, "k7f2"))
  local function unpack(with: string): {string}
    assert(Fs.write(tmp .. "/state.sealed", sealed))
    return answers(to, { { ["do"] = "empty" }, { ["do"] = "unpack", work = tmp, key = with, name = "one" }, { ["do"] = "secret", name = "openrouter" } })
  end
  local got = unpack(assert(Carry.key()))
  assert(got[1] == '{"empty":true}' and got[2]!:find("does not open", 1, true) ~= nil and got[3] == '{"value":""}', table.concat(got, " "))
  -- With no name the key alone is tried.
  assert(Fs.write(tmp .. "/state.sealed", sealed))
  got = answers(to, { { ["do"] = "unpack", work = tmp, key = key }, { ["do"] = "empty" } })
  assert(got[1] == '{"id":"k7f2"}' and got[2] == '{"empty":true}', table.concat(got, " "))
  got = unpack(key)
  assert(got[1] == '{"empty":true}' and got[3] == '{"value":"a key"}', table.concat(got, " "))
  assert(assert(Home.open(to)):read("secret.carried") == "one")
  got = unpack(key)
  assert(got[1] == '{"empty":false}' and got[2]!:find("has a desktop here already", 1, true) ~= nil, table.concat(got, " "))
  assert(not assert(Fs.status(tmp .. "/state.sealed")).exists)
end
