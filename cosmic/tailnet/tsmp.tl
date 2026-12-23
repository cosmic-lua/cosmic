--- TSMP, the messages Tailscale nodes send each other inside the tunnel
--- as IP packets of protocol 99, as Go's `net/packet` writes them: the
--- ping of `tailscale ping --tsmp` and its pong, which the peer's
--- Tailscale answers and not its IP stack.
--- @computes

-- TODO: the other messages: a reject, which tells a peer why its
-- connection was dropped (its filter, its shields), and a node's disco
-- key told to a peer whose map is behind; both are passed over. Waits
-- on a program that shows a peer's reasons, or a tailnet whose control
-- is often out of reach.

--- The first byte of each kind.
local PING <const> = "p"
local PONG <const> = "o"

--- The bytes of data a ping carries and its pong returns.
local DATA_BYTES <const> = 8

--- A TSMP message read.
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

--- The payload of a ping carrying the 8 bytes `data`.
function Tsmp.ping(data: string): string
  return PING .. data
end

--- The payload of the pong of the ping that carried `data`, from a node
--- whose peerapi listens at `port` (0 for none).
function Tsmp.pong(data: string, port: integer): string
  return PONG .. data .. string.pack(">I2", port)
end

--- The ping or pong that `payload` holds, nil for any other message or
--- one cut short. Bytes past those it reads are ignored, as Go does.
function Tsmp.parse(payload: string): Tsmp.Message?
  if #payload < 1 + DATA_BYTES then return nil end
  local first = payload:sub(1, 1)
  local data = payload:sub(2, 1 + DATA_BYTES)
  if first == PING then return { kind = "ping", data = data } end
  if first == PONG then return { kind = "pong", data = data } end
  return nil
end

return Tsmp
