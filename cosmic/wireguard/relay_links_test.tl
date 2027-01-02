--- A tunnel of [`cosmic.wireguard`] that goes through a relay ([`Wireguard.Options.relay`]) to one that has UDP.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Relay = require("cosmic.wireguard.relay")
local RelayLinks = require("cosmic.wireguard.relay_links")
local Server = require("cosmic.http.server")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")

Test.policy{ loopback = { "127.0.0.1" } }

local WAIT <const> = Clock.seconds(20)
local TOKEN <const> = ("t"):rep(Relay.TOKEN_LEAST)

--- A config of `key` at `address` whose one peer is `other` at `other_address`, with `more` lines of that peer.
local function config_of(key: Key.Secret, address: string, other: Key.Secret, other_address: string, more: string): Wireguard.Config
  return (assert(Wireguard.decode("[Interface]\nPrivateKey = " .. Codec.base64(key.secret) .. "\nAddress = " .. address ..
      "\n[Peer]\nPublicKey = " .. Codec.base64(other.public.bytes) .. "\nAllowedIPs = " .. other_address .. "\n" .. more)))
end

--- Answers one connection of `tunnel` at port 80 with what it reads.
local function answer_once(tunnel: Wireguard.Tunnel): Poll.Task
  local listener = assert(tunnel:listen(80))
  return Poll.spawn(function()
    while true do
      local conn = listener:accept()
      if conn == nil then return end
      local got = conn:read()
      if got is string then local _, _ = conn:write("heard " .. got) end
      local _, _ = conn:close()
    end
  end)
end

--- What port 80 of 10.0.0.1 answers to "hi", asked through `tunnel`.
local function ask(tunnel: Wireguard.Tunnel): string
  local conn <close> = assert(tunnel:dial("10.0.0.1", 80, { timeout_ns = WAIT }))
  assert(conn:write("hi"))
  local got = conn:read()
  assert(got is string)
  return got
end

--- Runs `fn` beside a tunnel `far` at 10.0.0.1 that takes UDP, with the config of its one client, whose Endpoint is
--- `far`'s, and a relay's port. The relay serves that endpoint and `more`, and `cut` ends the WebSockets that it
--- has, as a lost network does.
local function beside(fn: function(config: Wireguard.Config, port: integer, cut: function()))
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  local handle: (function(Server.Request): Server.Reply)? = nil
  local conns: mut {Stream.Duplex} = {}
  local troubles = assert(Server.serving({
    handle = function(req: Server.Request): Server.Reply
      local reply = handle!(req)
      local upgrade = reply.upgrade
      if upgrade == nil then return reply end
      return { status = reply.status, headers = reply.headers, upgrade = function(handed: Server.Upgraded)
        conns[#conns + 1] = handed.conn
        upgrade(handed)
      end }
    end,
  }, function(at: Net.Address)
    local far <close> = assert(Wireguard.start(config_of(b, "10.0.0.1", a, "10.0.0.2", ""), { host = "127.0.0.1" }))
    local endpoint = "127.0.0.1:" .. tostring(far:port()!)
    handle = Relay.new({ endpoints = { endpoint }, token = TOKEN, clients = 4, log = function(_: string)
    end })
    local _ = answer_once(far)
    fn(config_of(a, "10.0.0.2", b, "10.0.0.1", "Endpoint = " .. endpoint .. "\n"), at.port!, function()
      for _, conn in ipairs(conns) do
        local _, _ = conn:abort()
      end
      conns = {}
    end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function url_of(port: integer): string
  return "ws://127.0.0.1:" .. tostring(port) .. "/"
end

local function test_a_tunnel_goes_through_a_relay_and_again_after_a_loss()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  beside(function(config: Wireguard.Config, port: integer, cut: function())
    local tunnel <close> = assert(Wireguard.start(config, { relay = { url = url_of(port), token = TOKEN } }))
    assert(tunnel:port() == nil)
    assert(ask(tunnel) == "heard hi")
    cut()
    assert(ask(tunnel) == "heard hi")
  end)
end

local function test_what_the_relay_refuses_fails_the_start_and_shows_no_token()
  beside(function(config: Wireguard.Config, port: integer, _: function())
    local wrong = ("w"):rep(Relay.TOKEN_LEAST)
    local tunnel, why = Wireguard.start(config, { relay = { url = url_of(port), token = wrong } })
    assert(tunnel == nil and tostring(why):find("refuses the token", 1, true) ~= nil, tostring(why))
    assert(tostring(why):find(wrong, 1, true) == nil)

    local peer = config.peers[1]!
    local elsewhere: Wireguard.Config = { secret = config.secret, addresses = config.addresses, dns = {}, search = {},
      peers = { { public = peer.public, allowed_ips = peer.allowed_ips, keepalive_seconds = 0, endpoint = "127.0.0.1:9" } } }
    tunnel, why = Wireguard.start(elsewhere, { relay = { url = url_of(port), token = TOKEN } })
    assert(tunnel == nil and tostring(why):find("does not serve 127.0.0.1:9", 1, true) ~= nil, tostring(why))

    local nowhere: Wireguard.Config = { secret = config.secret, addresses = config.addresses, dns = {}, search = {},
      peers = { { public = peer.public, allowed_ips = peer.allowed_ips, keepalive_seconds = 0 } } }
    tunnel, why = Wireguard.start(nowhere, { relay = { url = url_of(port), token = TOKEN } })
    assert(tunnel == nil and tostring(why):find("no peer has an Endpoint", 1, true) ~= nil, tostring(why))
  end)
  local key, other = Key.generate("x25519"), Key.generate("x25519")
  local config = config_of(key, "10.0.0.2", other, "10.0.0.1", "Endpoint = 192.0.2.1:1\n")
  for _, url in ipairs({ "https://relay.example/", "wss://relay.example/?endpoint=x", "wss://a:b@relay.example/", "relay" }) do
    local tunnel, why = Wireguard.new(config, { relay = { url = url, token = TOKEN } })
    assert(tunnel == nil and tostring(why):find("the relay's URL uses wss://", 1, true) ~= nil, tostring(why))
  end
  local tunnel, why = Wireguard.new(config, { relay = { url = "wss://relay.example/", token = "short" } })
  assert(tunnel == nil and tostring(why):find("at least 32", 1, true) ~= nil, tostring(why))
end

--- A web page's WebSocket that takes what is written and says nothing, at `listener`; `count` is told of each.
local function mute(listener: Net.Listener, count: function()): function(string, {string}, integer): (Stream.Duplex) | (nil, Failure)
  return function(_: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
    count()
    return Net.dial("127.0.0.1", listener.address.port!)
  end
end

--- Only a handshake that goes unanswered says that a WebSocket is dead: a keepalive is never answered, and a
--- handshake given up long ago says nothing.
local function test_a_dead_web_socket_is_opened_again_and_a_quiet_one_is_kept()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local record Case
    what: string
    kind: integer
    size: integer
    --- How long after one datagram the next goes, and the longest between two tries of one handshake.
    apart_ms: integer
    tries_ms: integer
    again: boolean
  end
  local cases: {Case} = {
    { what = "keepalives", kind = 4, size = 32, apart_ms = 20, tries_ms = 60000, again = false },
    { what = "handshakes far apart", kind = 1, size = 148, apart_ms = 100, tries_ms = 1, again = false },
    { what = "tries of one handshake", kind = 1, size = 148, apart_ms = 20, tries_ms = 60000, again = true },
  }
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    for _, case in ipairs(cases) do
      local opened = 0
      Pages.web_socket = mute(listener, function() opened = opened + 1 end)
      local links = assert(RelayLinks.new({ url = "wss://relay.example/", token = TOKEN }, function(_: string, _: string)
      end))
      links.silence_ns, links.tries_ns = Clock.ms(50), Clock.ms(case.tries_ms)
      assert(links:open({ "192.0.2.1:1" }))
      assert(not links:send("192.0.2.1:1", ("x"):rep(Relay.DATAGRAM_MOST + 1)))
      local task = Poll.spawn(function() links:keep(links.lines["192.0.2.1:1"]!) end)
      local datagram = string.pack("<I4", case.kind) .. ("x"):rep(case.size - 4)
      local until_ns = Clock.monotonic_ns() + (if case.again then WAIT else Clock.ms(1500) end)
      while opened < 2 and Clock.monotonic_ns() < until_ns do
        local _ = links:send("192.0.2.1:1", datagram)
        local _, _ = Clock.sleep(Clock.ms(case.apart_ms))
      end
      task:cancel()
      assert((opened > 1) == case.again, case.what .. ": opened " .. tostring(opened))
    end
  end)
end

local function test_a_web_socket_that_never_opens_ends_at_the_timeout()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  local config = config_of(a, "10.0.0.2", b, "10.0.0.1", "Endpoint = 192.0.2.1:1\n")
  Poll.run(function()
    Pages.web_socket = function(_: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
      local _, late = Clock.sleep(Clock.seconds(60))
      return nil, late or Failure.new("never")
    end
    local began = Clock.monotonic_ns()
    local tunnel, why = Wireguard.start(config, { relay = { url = "wss://relay.example/", token = TOKEN } }, Clock.ms(200))
    assert(tunnel == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - began < Clock.seconds(30))
  end)
end

--- What a web page gives: a WebSocket as a stream, whose reads hold parts of datagrams and several at once.
local function test_the_web_socket_of_a_page_is_a_stream_of_bytes()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  beside(function(config: Wireguard.Config, _: integer, _: function())
    local endpoint = config.peers[1]!.endpoint!
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local udp <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local tasks: mut {Poll.Task} = {}
    local _ <close> = Defer.new(function()
      for _, task in ipairs(tasks) do
        task:cancel()
      end
    end)
    local asked = ""
    tasks[1] = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      local back = Poll.spawn(function()
        while true do
          local packet = udp:receive()
          if packet == nil then return end
          local framed = Relay.framed(packet.data)
          assert(conn:write(framed:sub(1, 1)))
          assert(conn:write(framed:sub(2)))
        end
      end)
      local _ <close> = Defer.new(function() back:cancel() end)
      local frames = Relay.frames()
      local host, port = endpoint:match("^(.+):(%d+)$")
      while true do
        local bytes = conn:read(100)
        if not bytes is string then return end
        frames:feed(bytes, function(datagram: string)
          assert(udp:send(datagram, Net.udp(host!, math.tointeger(tonumber(port!))!)))
        end)
      end
    end)
    Pages.web_socket = function(url: string, protocols: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
      asked = url .. " " .. table.concat(protocols, " ")
      return Net.dial("127.0.0.1", listener.address.port!)
    end
    local tunnel <close> = assert(Wireguard.start(config, { relay = { url = "wss://relay.example/wg", token = TOKEN } }))
    assert(ask(tunnel) == "heard hi")
    assert(asked == "wss://relay.example/wg?endpoint=" .. endpoint:gsub(":", "%%3A") .. " " .. Relay.PROTOCOL ..
        " token." .. TOKEN, asked)
  end)
end
