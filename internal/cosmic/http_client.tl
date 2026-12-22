--- Which client of [`cosmic.http`] answers [`Http.Options.script`]: curl,
--- which carries what goes over the network, or the HTTP/1.1 client in
--- Teal that replaces it. Tests set it, to hold both to the same rules.

local record http_client
  --- Whether a scripted request goes through the Teal client.
  mut teal: boolean
end

http_client.teal = false

return http_client
