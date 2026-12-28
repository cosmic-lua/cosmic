--- Worked examples for [`cosmic.net`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

--- The TCP and UDP examples bind on the worker's own loopback.
Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A loopback server on a kernel-chosen port: `close` (here, the `<close>` variable leaving scope) closes its
--- listener. Every wait is bounded by `timeout_ns`, which accepted connections inherit. Use a [`Net.unix`] address
--- for a socket file instead.
function Example.listen()
  do
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.connect(server.address))
    local conn <close> = assert(server:accept())
    assert(client:write("ping\n"))
    local line, why = Stream.lines(conn):next()
    assert(line is string, tostring(why))
    print(line)
    assert(line == "ping", line)
  end
end

--- A request and response: `shutdown("write")` signals the end of the request while the client keeps reading the
--- response. This suits a request that ends at end of file. Do not half-close after a framed request (HTTP or a
--- length prefix): the server may treat it as a full close and send nothing back. For HTTP over a unix socket, use
--- [`Http.request`] with `via`. The server closes its end when its block ends, which ends the client's read.
function Example.connect()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  assert(client:write("status"))
  assert(client:shutdown("write"))
  do
    local conn <close> = assert(server:accept())
    local request = assert(Stream.read_all(conn))
    assert(conn:write(if request == "status" then "ok" else "unknown" end))
  end
  local answer = assert(Stream.read_all(client))
  print(answer)
  assert(answer == "ok", answer)
end

--- A TCP server on the loopback at a port the kernel chose, which the
--- listener's `address` names for a client to connect to.
function Example.tcp()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  print(assert(server.address.port) > 0)
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local conn <close> = assert(server:accept())
  assert(client:write("hello"))
  local hello, _ = conn:read()
  assert(hello == "hello")
end

--- UDP: [`Net.datagram`] binds a socket, and each `send` and `receive`
--- is one whole datagram, to or from an address of its own. Nothing is
--- connected, so the receiver replies to the address its packet came from.
function Example.datagram()
  local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  local client <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  assert(client:send("ping", server.address))
  local question = assert(server:receive(Clock.seconds(5)))
  assert(server:send("pong", question.address))
  local answer = assert(client:receive(Clock.seconds(5)))
  print(question.data, answer.data)
  assert(question.data == "ping" and answer.data == "pong")
end

--- The loopback interface's IPv4 address, which names it as the `via`
--- of an IPv4 group, from [`Net.interfaces`].
local function loopback_address(): string
  for _, interface in ipairs((assert(Net.interfaces()))) do
    if interface.loopback and interface.up then
      for _, address in ipairs(interface.addresses) do
        if address.family == "ipv4" then return address.address end
      end
    end
  end
  error("no loopback interface has an IPv4 address")
end

--- [`Net.interfaces`] lists the machine's interfaces, to pick the `via`
--- of a multicast call from: an IPv4 group takes one of the interface's
--- IPv4 addresses, an IPv6 group its `index`.
function Example.interfaces()
  for _, interface in ipairs((assert(Net.interfaces()))) do
    print(interface.name, interface.index, interface.up, interface.multicast, #interface.addresses)
  end
  local via = loopback_address()
  print(via)
  assert(via:find("127.", 1, true) == 1, via)
end

--- Multicast: a socket that joins a group receives datagrams sent to that group and port. Binding to the group with
--- `shared` lets other members on the machine share the port. The sender does not need to join the group; it calls
--- `set_multicast` to choose the outgoing interface (here the loopback) and the hop limit.
function Example.multicast()
  local via = loopback_address()
  local group = "239.255.77.99"
  local member <close> = assert(Net.datagram(Net.udp(group, 0), { shared = true }))
  assert(member:join(group, via))
  local sender <close> = assert(Net.datagram(Net.udp(via, 0)))
  assert(sender:set_multicast({ via = via, hops = 1 }))
  assert(sender:send("hello, group", Net.udp(group, assert(member.address.port))))
  local packet = assert(member:receive(Clock.seconds(5)))
  print(packet.data)
  assert(packet.data == "hello, group")
  assert(member:leave(group, via))
end

--- A server that handles each connection in its own [`Poll.run`] task, so other connections are served while one
--- waits to be read.
function Example.accept()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  Poll.run(function()
    Poll.spawn(function()
      for _ = 1, 2 do
        local conn = assert(server:accept())
        Poll.spawn(function()
          local name, why = Stream.lines(conn):next()
          assert(name is string, tostring(why))
          assert(conn:write("hello, " .. name .. "\n"))
          assert(conn:close())
        end)
      end
    end)
    local quiet <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    assert(client:write("world\n"))
    local greeting, why = Stream.lines(client):next()
    assert(greeting is string, tostring(why))
    print(greeting)
    assert(greeting == "hello, world")
    assert(quiet:write("quiet\n"))
    local said, _ = Stream.lines(quiet):next()
    assert(said == "hello, quiet")
  end)
end

--- A line-echo server on the loopback that handles each connection in its own task until [`Server.stop`]. Here
--- `on_ready` runs as the client once the server listens, and stops the server after it replies.
function Example.serve()
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    limits = { connections = 64 },
    timeout_ns = Clock.seconds(5),
    grace_ns = Clock.seconds(1),
    serve = function(conn: Net.Conn)
      local lines = Stream.lines(conn)
      for line in lines:each() do
        assert(conn:write(line .. "\n"))
      end
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local client <close> = assert(Net.connect(assert(addresses[1]), { timeout_ns = Clock.seconds(5) }))
      assert(client:write("hello\n"))
      local answer, why = Stream.lines(client):next()
      assert(answer is string, tostring(why))
      print(answer)
      assert(answer == "hello", answer)
      server:stop()
    end,
  })
end

--- A line-echo server on a loopback port that runs while its client runs. The second function receives the port as
--- the client, and the server stops once it returns.
function Example.with_loopback()
  Net.with_loopback(function(conn: Net.Conn)
    for line in Stream.lines(conn):each() do
      assert(conn:write(line .. "\n"))
    end
  end, function(port: integer)
    local client <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) }))
    assert(client:write("hello\n"))
    local answer, why = Stream.lines(client):next()
    assert(answer is string, tostring(why))
    print(answer)
    assert(answer == "hello", answer)
  end)
end

return Example
