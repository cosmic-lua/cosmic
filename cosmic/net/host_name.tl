--- @public
--- Classifies a host name or numeric address before any lookup. The tailnet proxy ([`cosmic.tailnet.proxy`]) and
--- desktop connections use this module to decide which hosts are never queried on the public network. Host strings
--- come from callers or clients, so no function here raises.

local Address = require("cosmic.relay.address")
local Ip = require("cosmic.net.ip")

local record HostName
end

--- Returns `host` in lower case with no final dot, for comparing names.
function HostName.bare(host: string): string
  return (host:lower():gsub("%.+$", ""))
end

--- Returns true if `host` is `domain` or a name under it, ignoring case and a final dot. Returns false when `domain`
--- is "".
function HostName.under(host: string, domain: string): boolean
  local suffix = "." .. HostName.bare(domain)
  return suffix ~= "." and ("." .. HostName.bare(host)):sub(-#suffix) == suffix
end

--- Returns true if `host` belongs to this machine or its local network: a loopback, private, link-local, or
--- unspecified (`0.0.0.0`, `::`) address, a single-label name, or a name under `localhost` or `local`. A single-label
--- number (`134744072`) returns false because a resolver may treat it as a public address.
function HostName.is_local(host: string): boolean
  local name = HostName.bare(host)
  if Address.is_local(name) then return true end
  if name:find(".", 1, true) ~= nil then
    return HostName.under(name, "localhost") or HostName.under(name, "local")
  end
  return name ~= "" and not Ip.partial(name) and name:find(":", 1, true) == nil
end

return HostName
