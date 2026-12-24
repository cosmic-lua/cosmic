-- DNS messages (RFC 1035), as the core reads them for [`cosmic.dns`].
--- @kind binding

local type DnsMessage = require("internal.cosmic.dns_message")

local record dns
  -- The message in the bytes `data`, as [`cosmic.dns.decode`] gives it; or nil and why it is refused, without the
  -- module's name.
  decode: function(data: string): (DnsMessage.Message) | (nil, string)
end

return dns
