--- One end of a new socket pair, sent to another process over a unix
--- stream channel, and held here until it is let go of on purpose.
---
--- macOS shuts a socket in flight that no process holds: its sweep of
--- such sockets, which any closed unix socket starts, does not spare one
--- a message still carries. So a sender that closes its copy before the
--- receiver has taken its own loses the connection, only on macOS and
--- only sometimes. This module alone calls `sendfds` outside a test
--- (internal/build/tree_checks/readers.tl's `senders` holds the tree to
--- that), and what it returns is no socket but a [`Handoff.Sent`], whose
--- `release` says when to call it.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")

local raw = require("internal.cosmic.socket")

--- This process's copy of an end it sent, which [`Handoff.pass`] makes.
local class Sent
  --- Internal: the copy.
  socket: raw.Socket

  --- Closes the copy: once the receiver has said it took its own, or is
  --- gone, or the connection is given up, and not before.
  function release(self)
    local _, _ = self.socket:close()
  end
end

local record Handoff
  type Sent = Sent

  --- What [`pass`] made: the end kept here, and the copy of the other.
  record Passed
    --- The end this process keeps, connected to the one it sent.
    mine: raw.Socket
    --- The copy of the end sent, to hold until the receiver answers.
    sent: Sent
  end
end

--- Sends a copy of the socket `fd` over `channel`, waiting for a full one as [`Handoff.pass`] does. The caller keeps its own
--- until the receiver has taken the copy. Returns nil and why if it is not sent.
function Handoff.copy(channel: integer, fd: integer, deadline: integer, stopped?: function(): boolean): (true) | (nil, string)
  local sent, why, errno = raw.sendfds(channel, { fd })
  while not sent and errno == raw.EAGAIN do
    local left = deadline - Clock.monotonic_ns()
    local ready, _ = Poll.writable(channel, math.max(1, left))
    if not ready or left <= 0 or (stopped ~= nil and stopped()) then break end
    sent, why, errno = raw.sendfds(channel, { fd })
  end
  if not sent then return nil, tostring(why) end
  return true
end

--- Makes a pair of connected sockets and sends one end over `channel`,
--- waiting for a full one until `deadline`; both ends are closed where it
--- is not sent. In a task of [`Poll.run`]. `channel` is the unix stream socket to
--- send over, nonblocking. `deadline` is when to give up, on [`Clock.monotonic_ns`].
--- `stopped` is whether to give up now, asked after each wait. Returns both ends, or
--- nil and why there are none, "" otherwise.
function Handoff.pass(channel: integer, deadline: integer, stopped?: function(): boolean): Handoff.Passed?, string
  local pair, pair_why = raw.pair()
  if pair == nil then return nil, "a socket pair: " .. pair_why end
  local mine, other = pair[1]!, pair[2]!
  local sent, why = Handoff.copy(channel, other:fd(), deadline, stopped)
  if not sent then
    local _, _ = other:close()
    local _, _ = mine:close()
    return nil, why
  end
  return { mine = mine, sent = { socket = other } }, ""
end

return Handoff
