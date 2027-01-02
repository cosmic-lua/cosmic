--- Blocking connects and waits over the raw socket table, for the core's tests. The raw socket table only starts a
--- connection (`start`) and reports whether it succeeded (`connected`); every wait goes through [`Poll.wait`], as in
--- [`Net.connect`].

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Errnos = require("internal.cosmic.errnos")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

local record socket_fixture
  --- What listens at one port number, over TCP and over UDP.
  record Port
    tcp: Net.Listener
    udp: Net.Datagram
  end
end

--- Converts `timeout_ms` to nanoseconds for [`Poll.wait`], returning nil (no limit) for -1.
local function limit(timeout_ms: integer): integer?
  if timeout_ms < 0 then return nil end
  return Clock.ms(timeout_ms)
end

--- Connects a stream socket to `address`, waiting at most `timeout_ms` (-1 for no limit) for a TCP connection.
--- Returns the socket, or nil, an error message, and the errno (0 if the wait failed rather than the connection). A
--- Unix socket connects or fails at once in `start`.
function socket_fixture.connect(address: raw_socket.Address, timeout_ms: integer): (raw_socket.Socket) | (nil, string, integer)
  local socket, trouble, errno = raw.start(address)
  if socket == nil then return nil, trouble, errno end
  -- A Unix connection is made or refused by `start` itself, with no wait, so an allocation test that connects one
  -- counts no allocation from Poll.
  if address.kind == "unix" then return socket end
  local ready, why = Poll.writable(socket:fd(), limit(timeout_ms))
  if not ready then
    local _, _ = socket:close()
    return nil, why.message, 0
  end
  local made, refused, number = raw.connected(socket:fd())
  if not made then
    local _, _ = socket:close()
    return nil, refused, number
  end
  return socket
end

--- Waits with [`Poll.wait`] up to `timeout_ms` (-1 for no limit) until `fd` is readable (or ready to accept for a
--- listener), or writable if `writable` is true.
function socket_fixture.wait(fd: integer, writable: boolean, timeout_ms: integer): (true) | (nil, Failure)
  return Poll.wait(fd, if writable then sys.POLLOUT else sys.POLLIN end, limit(timeout_ms))
end

--- Listens at a TCP port of 127.0.0.1 and the UDP port of the same number. Another program can have the UDP port of the
--- TCP port that the system chose, so this asks for another one then.
function socket_fixture.at_one_port(): socket_fixture.Port
  local trouble = ""
  for _ = 1, 20 do
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local datagrams, why = Net.datagram(Net.udp("127.0.0.1", assert(listener.address.port)))
    if datagrams ~= nil then return { tcp = listener, udp = datagrams } end
    assert(listener:close())
    assert(Errnos.name(why.errno) == "EADDRINUSE", tostring(why))
    trouble = tostring(why)
  end
  error("no port is free for both TCP and UDP: " .. trouble)
end

return socket_fixture
