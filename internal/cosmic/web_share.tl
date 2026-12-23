--- Internal: a client's share of what a [`cosmic.web`] app holds open at
--- once -- event streams and WebSockets, counted together against the
--- app's `max_streams` and `max_streams_per_client` -- and the key that
--- [`Web.oidc`] limits a client's logins by.

local Ip = require("internal.cosmic.ip")
local type Types = require("cosmic.web.types")

local record Share end

--- The key of `req`'s client for a count of what it holds: its address
--- bytes, an IPv6 address's first 8 (a /64, which one host commonly
--- holds whole), an IPv4-mapped one's 4. Nil for a client not counted:
--- none, or one on the loopback, which is this machine (a development
--- server's browser, or a proxy beside the app that `trusted_proxy` does
--- not name, whose visitors would all be one client).
function Share.client_key(req: Types.Request): string?
  local client = req.client
  if client == nil or Ip.loopback(client.host) then return nil end
  local bytes = Ip.address(client.host)
  if bytes == nil then return nil end
  bytes = Ip.unmapped(bytes)
  local key = string.char(table.unpack(bytes))
  return if #key == 16 then key:sub(1, 8) else key end
end

--- Why `app` holds no more open, `what` its name for them ("streams"), for
--- the client of [`client_key`]; nil where it does.
function Share.refusal(app: Types.App, client: string?, what: string): string?
  if app.stream_count >= app.stream_limit then return "too many open " .. what end
  if client ~= nil and (app.client_streams[client] or 0) >= app.client_stream_limit then
    return "too many open " .. what .. " from this client"
  end
  return nil
end

--- Counts one more held by the client of [`client_key`], until [`Share.leave`].
function Share.take(app: Types.App, client: string?)
  if client ~= nil then app.client_streams[client] = (app.client_streams[client] or 0) + 1 end
end

--- Counts one fewer.
function Share.leave(app: Types.App, client: string?)
  if client == nil then return end
  local left = (app.client_streams[client] or 1) - 1
  if left > 0 then app.client_streams[client] = left else app.client_streams[client] = nil end
end

return Share
