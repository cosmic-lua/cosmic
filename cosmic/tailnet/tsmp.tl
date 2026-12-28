--- TSMP messages travel between Tailscale nodes inside the tunnel as IP protocol 99 packets, matching Go's
--- `net/packet`. This module handles the ping of `tailscale ping --tsmp` and its pong, which the peer's Tailscale
--- replies to rather than its IP stack.
--- @computes

-- TODO: handle the other TSMP messages: reject (why a peer dropped a connection, such as its filter or shields) and
-- disco key (sent to a peer whose map is behind). Both are ignored for now. Waits on a program that shows a peer's
-- reasons, or a tailnet whose control is often out of reach.

--- The first byte of each kind.
local PING <const> = "p"
local PONG <const> = "o"

--- The bytes of data a ping carries and its pong returns.
local DATA_BYTES <const> = 8

--- A parsed TSMP message.
local record TsmpMessage
  --- Which one it is.
  kind: "ping" | "pong"
  --- The 8 bytes of a ping, which its pong returns.
  data: string
end

local record Tsmp
  type Message = TsmpMessage
  --- The IP protocol number.
  PROTOCOL: integer
  --- How many bytes of data a ping carries.
  DATA_BYTES: integer
end

Tsmp.PROTOCOL = 99
Tsmp.DATA_BYTES = DATA_BYTES

--- Returns the payload of a ping carrying the 8 bytes `data`.
function Tsmp.ping(data: string): string
  return PING .. data
end

--- Returns the pong payload for a ping carrying `data`, from a node whose peerapi listens on `port` (0 for none).
function Tsmp.pong(data: string, port: integer): string
  return PONG .. data .. string.pack(">I2", port)
end

--- Returns the ping or pong in `payload`, or nil for any other message or a truncated one. Extra trailing bytes are
--- ignored, as in Go.
function Tsmp.parse(payload: string): Tsmp.Message?
  if #payload < 1 + DATA_BYTES then return nil end
  local first = payload:sub(1, 1)
  local data = payload:sub(2, 1 + DATA_BYTES)
  if first == PING then return { kind = "ping", data = data } end
  if first == PONG then return { kind = "pong", data = data } end
  return nil
end

return Tsmp
