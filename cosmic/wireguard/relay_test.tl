--- [`cosmic.wireguard.relay`]: who it serves, and what it carries. Each test holds a rule of
--- doc/decisions/0007-wireguard-relay.md.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Relay = require("cosmic.wireguard.relay")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")

Test.policy{ loopback = { "127.0.0.1" } }

local TOKEN <const> = ("t"):rep(Relay.TOKEN_LEAST)
local WAIT_NS <const> = Clock.seconds(10)

--- A message of type `kind` and `size` bytes, `fill` in its body.
local function message(kind: integer, size: integer, fill: string): string
  return string.pack("<I4", kind) .. fill:rep(size - 4)
end

--- A UDP socket on the loopback, and its endpoint.
local function peer(): Net.Datagram, string
  local socket = assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = WAIT_NS }))
  return socket, "127.0.0.1:" .. tostring(socket.address.port!)
end

--- Runs `fn` with what connects to a relay for `endpoints` whose pages may come from `origins`: a token (nil for
--- none), a query and an origin ("own" for the relay's) give a socket, or nil and why. Returns the relay's lines.
local function relayed(endpoints: {string}, origins: {string},
                       fn: function(connect: function(token: string?, query: string, origin?: string): (WebSocket.Socket?, string))): {string}
  local said: mut {string} = {}
  local handle = Relay.new({ endpoints = endpoints, token = TOKEN, origins = origins, clients = 2,
    log = function(line: string) said[#said + 1] = line end })
  local troubles = assert(Server.serving({ handle = handle }, function(at: Net.Address)
    fn(function(token: string?, query: string, origin?: string): WebSocket.Socket?, string
      local protocols: mut {string} = { Relay.PROTOCOL }
      if token ~= nil then protocols[#protocols + 1] = "token." .. token end
      local ws, why = WebSocket.connect("ws://127.0.0.1:" .. tostring(at.port!) .. "/" .. query,
        { protocols = protocols, origin = if origin == "own" then "http://127.0.0.1:" .. tostring(at.port!) else origin end,
          timeout_ns = WAIT_NS })
      if ws == nil then return nil, tostring(why) end
      return ws, ""
    end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  return said
end

local function test_only_a_client_with_the_token_is_served_and_only_to_a_named_endpoint()
  local socket <close>, endpoint = peer()
  local other <close>, unnamed = peer()
  local wrong = ("u"):rep(#TOKEN)
  local record Case
    token?: string
    query: string
    origin?: string
    status: string
  end
  local named = "?endpoint=" .. endpoint
  local cases: {Case} = {
    { query = named, status = "401" },
    { token = wrong, query = named, status = "401" },
    { token = "", query = named, status = "401" },
    { token = TOKEN .. "t", query = named, status = "401" },
    -- Without the token, nothing tells which endpoints there are.
    { token = wrong, query = "?endpoint=" .. unnamed, status = "401" },
    { token = TOKEN, query = "", status = "400" },
    { token = TOKEN, query = "?endpoint=" .. unnamed, status = "403" },
    { token = TOKEN, query = "?endpoint=" .. unnamed .. "&endpoint=" .. endpoint, status = "403" },
    { token = TOKEN, query = named, origin = "https://evil.example", status = "403" },
    { token = TOKEN, query = named, origin = "own", status = "403" },
  }
  local said = relayed({ endpoint }, { "https://app.example.com" }, function(connect)
    for i, case in ipairs(cases) do
      local ws, why = connect(case.token, case.query, case.origin)
      assert(ws == nil and why:find(case.status, 1, true) ~= nil, tostring(i) .. ": " .. why)
    end
    local page = assert(connect(TOKEN, named, "https://app.example.com"))
    assert(page.protocol == Relay.PROTOCOL)
    local second = assert(connect(TOKEN, named))
    local third, full = connect(TOKEN, named)
    assert(third == nil and full:find("503", 1, true) ~= nil, full)
    assert(second:close())
    assert(page:close())
  end)
  local lines = table.concat(said, "\n")
  assert(lines:find(TOKEN, 1, true) == nil and lines:find(wrong, 1, true) == nil, lines)
  -- Strangers fill no log: the five of them made one line.
  local _, strangers = lines:gsub("no token", "")
  assert(strangers == 1 and lines:find("is wrong", 1, true) == nil, lines)
  assert(lines:find("--origin https://evil.example", 1, true) ~= nil, lines)
  assert(lines:find("2 are served, the most at once", 1, true) ~= nil, lines)
  assert(#assert(socket).address.host! > 0 and #assert(other).address.host! > 0)
end

local function test_datagrams_cross_whole_however_the_messages_are_cut()
  local socket <close>, endpoint = peer()
  local stranger <close> = (peer())
  local _ = relayed({ endpoint }, {}, function(connect)
    local ws = assert(connect(TOKEN, "?endpoint=" .. endpoint))
    local first, second = message(1, 148, "a"), message(4, 1452, "b")
    local bytes = Relay.framed(first) .. Relay.framed(second)
    assert(ws:send(bytes:sub(1, 151), "binary"))
    assert(ws:send(bytes:sub(152), "binary"))
    local got = assert(socket:receive())
    assert(got.data == first)
    local from = got.address
    assert(assert(socket:receive()).data == second)

    -- From another source than the endpoint, or no message of WireGuard: dropped.
    assert(stranger:send(message(2, 92, "x"), Net.udp("127.0.0.1", from.port!)))
    assert(socket:send("hello", Net.udp("127.0.0.1", from.port!)))
    local answer = message(2, 92, "c")
    assert(socket:send(answer, Net.udp("127.0.0.1", from.port!)))
    local back = assert(ws:receive(WAIT_NS))
    assert(back.kind == "binary" and back.data == Relay.framed(answer))
    assert(ws:close())
  end)
end

local function test_a_client_that_sends_anything_else_is_cut_off()
  local socket <close>, endpoint = peer()
  local sound = message(3, 64, "s")
  local said = relayed({ endpoint }, {}, function(connect)
    for _, bad in ipairs({ message(1, 147, "a"), message(4, 31, "a"), message(5, 148, "a"), "\1\1\0\0" .. ("a"):rep(144), "" }) do
      local ws = assert(connect(TOKEN, "?endpoint=" .. endpoint))
      assert(ws:send(Relay.framed(sound) .. Relay.framed(bad) .. Relay.framed(sound), "binary"))
      local last = assert(ws:receive(WAIT_NS))
      assert(last.kind == "close" and last.code == 1008)
      assert(assert(socket:receive()).data == sound)
      -- Nothing that follows the bad one goes.
      local more = socket:receive(0)
      assert(more == nil)
    end
    local long = assert(connect(TOKEN, "?endpoint=" .. endpoint))
    assert(long:send(string.pack(">I2", Relay.DATAGRAM_MOST + 1), "binary"))
    assert(assert(long:receive(WAIT_NS)).code == 1008)
    local ws = assert(connect(TOKEN, "?endpoint=" .. endpoint))
    assert(ws:send("text"))
    assert(assert(ws:receive(WAIT_NS)).code == 1008)
  end)
  assert(table.concat(said, "\n"):find("was cut off: it sent something that is not a WireGuard message", 1, true) ~= nil)
end

local function test_a_short_token_or_a_bad_endpoint_raises()
  local function log(_: string) end
  Test.raises(function()
    local _ = Relay.new({ endpoints = {}, token = "short", clients = 1, log = log })
  end, "fewer than 32")
  Test.raises(function()
    local _ = Relay.new({ endpoints = { "nas" }, token = TOKEN, clients = 1, log = log })
  end, "nas is not host:port")
end
