--- The addresses, as text, at which a program serves files with 9P ([`Directory.mount`]).

local Url = require("cosmic.url")

local record ninep_address
end

--- Returns the host and the port of `address`, `tcp://HOST:PORT`. Returns nil and the reason if it has no port, or more than these.
function ninep_address.tcp(address: string): (string, integer) | (nil, string)
  local parts, why = Url.parse(address)
  if parts == nil then return nil, why.message end
  local port = parts.port
  if port == nil or port == 0 then
    return nil, "a tcp:// address ends with a port, as tcp://HOST:564 does"
  end
  if parts.userinfo ~= nil or parts.path ~= "" or parts.query ~= nil or parts.fragment ~= nil then
    return nil, "a tcp:// address has a host and a port only, as tcp://HOST:564 does"
  end
  return parts.host, port
end

--- Returns the reason if `address` is not a URL at which files can be mounted, or nil if it is one.
function ninep_address.trouble(address: string): string?
  local scheme = address:match("^(%a[%w+.-]*)://")
  local named = if scheme ~= nil then scheme:lower() else "" end
  if named == "ws" or named == "wss" then return nil end
  if named ~= "tcp" then return "the address is not a URL with tcp://, ws:// or wss://" end
  local host, why = ninep_address.tcp(address)
  return if host == nil then why else nil end
end

return ninep_address
