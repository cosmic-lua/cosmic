local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.socket")

Test.policy{ loopback = { "127.0.0.1" } }

--- The keepalive a socket's descriptor holds: whether it is on, and
--- its quiet time, interval and probes.
local function settings(fd: integer): raw.KeepaliveSettings
  return assert(raw.keepalive_settings(fd))
end

--- Asserts that `fd` probes after `seconds` quiet, each `seconds` more,
--- 9 times; `what` names it.
local function probes_at(fd: integer, seconds: integer, what: string)
  local held = settings(fd)
  assert(held.on, what .. " has keepalive off")
  assert(held.idle == seconds and held.interval == seconds and held.probes == 9,
    what .. ": " .. tostring(held.idle) .. " s, " .. tostring(held.interval) .. " s, " ..
      tostring(held.probes) .. " probes")
end

--- A connected pair at a listener made with `listen`, the client made
--- with `connect`.
local record Pair
  server: Net.Listener
  client: Net.Conn
  accepted: Net.Conn
end

local function pair(listen?: Net.ListenOptions, connect?: Net.ConnectOptions): Pair
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0), listen))
  local opts: Net.ConnectOptions = connect or {}
  local client = assert(Net.connect(server.address, {
    timeout_ns = Clock.seconds(5), keepalive_ns = opts.keepalive_ns,
  }))
  local accepted = assert(server:accept())
  return { server = server, client = client, accepted = accepted }
end

--- Closes each socket of `p`.
local function closed(p: Pair)
  local _, _ = p.client:close()
  local _, _ = p.accepted:close()
  local _, _ = p.server:close()
end

--- Every TCP socket starts kept alive at 60 seconds: the listener, the
--- client, and the connection the listener accepts, which takes its
--- listener's from the kernel.
local function test_tcp_sockets_are_kept_alive_at_60_seconds_by_default()
  local p = pair()
  probes_at(p.server.fd, 60, "the listener")
  probes_at(p.client.fd, 60, "the client")
  probes_at(p.accepted.fd, 60, "the accepted connection")
  closed(p)
end

--- A client's `keepalive_ns` is rounded up to whole seconds; 0 turns
--- probes off.
local function test_a_clients_keepalive_ns_is_rounded_up_and_0_turns_it_off()
  local p = pair(nil, { keepalive_ns = Clock.ms(1500) })
  probes_at(p.client.fd, 2, "the client")
  probes_at(p.accepted.fd, 60, "the accepted connection")
  closed(p)
  local off = pair(nil, { keepalive_ns = 0 })
  assert(not settings(off.client.fd).on, "keepalive_ns = 0 left probes on")
  closed(off)
end

--- A listener's `keepalive_ns` is each accepted connection's.
local function test_a_listeners_keepalive_ns_is_each_accepted_connections()
  local p = pair({ keepalive_ns = Clock.seconds(5) })
  probes_at(p.server.fd, 5, "the listener")
  probes_at(p.accepted.fd, 5, "the accepted connection")
  probes_at(p.client.fd, 60, "the client")
  closed(p)
  local unprobed = pair({ keepalive_ns = 0 })
  assert(not settings(unprobed.accepted.fd).on, "a listener's keepalive_ns = 0 left its connection's probes on")
  closed(unprobed)
end

--- An adopted listener is kept alive as one made here is, or as
--- `keepalive_ns` says; the socket is the one its holder shares.
local function test_an_adopted_listener_is_kept_alive()
  local held <close> = assert(raw.listen(Net.tcp("127.0.0.1", 0), 4))
  assert(raw.keepalive(held:fd(), 0))
  local adopted <close> = assert(Net.listener_from(held:fd()))
  probes_at(adopted.fd, 60, "the adopted listener")
  local _seven <close> = assert(Net.listener_from(held:fd(), { keepalive_ns = Clock.seconds(7) }))
  probes_at(held:fd(), 7, "the listener its holder shares")
end

--- A unix connection ignores `keepalive_ns`: it listens, connects and
--- carries bytes as one with none does.
local function test_a_unix_address_ignores_keepalive_ns(tmp: string)
  local path = tmp .. "/k.sock"
  local server <close> = assert(Net.listen(Net.unix(path), { keepalive_ns = Clock.seconds(5) }))
  local client <close> = assert(Net.connect(Net.unix(path), { keepalive_ns = Clock.seconds(5) }))
  local accepted <close> = assert(server:accept())
  assert(client:write("ping"))
  assert(accepted:read() == "ping")
end

--- A `keepalive_ns` below 0 or past 32767 seconds raises, naming it.
local function test_a_keepalive_ns_out_of_range_raises_naming_it()
  local address = Net.tcp("127.0.0.1", 1)
  for _, bad in ipairs({ -1, Clock.seconds(32767) + 1 }) do
    Test.raises(function() local _, _ = Net.connect(address, { keepalive_ns = bad }) end,
      "net: opts.keepalive_ns must be nil or an integer from 0 to Clock.seconds(32767)")
    Test.raises(function()
      local _, _ = Net.listen(Net.tcp("127.0.0.1", 0), { keepalive_ns = bad })
    end,
      "net: keepalive_ns must be")
    Test.raises(function()
      local _, _ = Net.serve({ listeners = { Net.tcp("127.0.0.1", 0) }, serve = function(_: Net.Conn)
      end,
        listen = { keepalive_ns = bad } })
    end, "net: spec.listen.keepalive_ns must be")
  end
  Test.raises(function() local _, _ = raw.keepalive(0, 32768) end, "seconds must be from 0 to 32767")
end
