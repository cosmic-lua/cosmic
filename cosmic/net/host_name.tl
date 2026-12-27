--- @public
--- What a host's name or numeric address says of where it belongs, before
--- anyone is asked for it. The proxy into a tailnet
--- ([`cosmic.tailnet.proxy`]) and the desktop's connections decide by it
--- which hosts the public is never asked for. A host's text is the
--- caller's or a client's, so nothing here raises.

local Address = require("cosmic.relay.address")
local Ip = require("cosmic.net.ip")

local record HostName
end

--- `host` as names are compared: lower case, with no final dot.
function HostName.bare(host: string): string
  return (host:lower():gsub("%.+$", ""))
end

--- Whether `host` is `domain` or a name under it, in any case, with a final
--- dot or not. False for a `domain` of "".
function HostName.under(host: string, domain: string): boolean
  local suffix = "." .. HostName.bare(domain)
  return suffix ~= "." and ("." .. HostName.bare(host)):sub(-#suffix) == suffix
end

--- Whether `host` is this machine's or its own network's to name: an
--- address of the loopback, a private or a link-local network, or the
--- unspecified one (`0.0.0.0`, `::`), or a name of one label or
--- under `localhost` or `local`. A number of one label (`134744072`) is
--- not, as a resolver may read a public address in it.
function HostName.is_local(host: string): boolean
  local name = HostName.bare(host)
  if Address.is_local(name) then return true end
  if name:find(".", 1, true) ~= nil then
    return HostName.under(name, "localhost") or HostName.under(name, "local")
  end
  return name ~= "" and not Ip.partial(name) and name:find(":", 1, true) == nil
end

return HostName
