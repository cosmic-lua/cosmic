--- Blocking connects and waits over the raw socket table, for the core's
--- tests: the table itself only starts a connection (`start`) and says
--- whether it was made (`connected`), and every wait goes through
--- [`Poll.wait`], as [`Net.connect`]'s does.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local type raw_socket = require("cosmic.internal.socket")

local raw = require("cosmic.internal.socket")

local record socket_fixture
end

--- `timeout_ms` as [`Poll.wait`]'s nanoseconds: nil for -1, no limit.
local function limit(timeout_ms: integer): integer?
  if timeout_ms < 0 then return nil end
  return Clock.ms(timeout_ms)
end

--- A stream socket connected to `address`, waiting at most `timeout_ms`
--- (-1 for no limit) for a TCP connection to be made: the socket, or nil,
--- why and the errno (0 where the wait, not the connection, failed). A
--- unix one connects or fails at once, as `start` does.
function socket_fixture.connect(address: raw_socket.Address, timeout_ms: integer): (raw_socket.Socket) | (nil, string, integer)
  local socket, trouble, errno = raw.start(address)
  if socket == nil then return nil, trouble, errno end
  -- A unix connection is made or refused by `start` itself: no wait, so
  -- an allocation test that connects one counts no allocation of Poll's.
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

--- Waits until `fd` can be read (a listener: accepted), or written with
--- `writable`, at most `timeout_ms` (-1 for no limit): [`Poll.wait`].
function socket_fixture.wait(fd: integer, writable: boolean, timeout_ms: integer): (true) | (nil, Failure)
  return Poll.wait(fd, if writable then sys.POLLOUT else sys.POLLIN end, limit(timeout_ms))
end

return socket_fixture
