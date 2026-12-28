--- Client identity from the certificate a client presented over mutual TLS. When a server's `tls` asks for a client
--- certificate ([`cosmic.tls.CertsOptions.clients`]), the handshake verifies it and the app reads it here.
---
---     local type Tls = require("cosmic.tls")
---     local Web = require("cosmic.web")
---
---     local app = Web.app{
---       routes = {
---         Web.get("/", function(req: Web.Request): Web.Response
---           local peer = assert(Web.who(req).client_cert)
---           return Web.text("hello " .. (peer.uris[1] or peer.subject))
---         end),
---       },
---       middleware = { Web.require_client_cert(function(peer: Tls.Peer): boolean
---         return peer.uris[1] == "spiffe://example.com/deploy"
---       end) },
---     }
---
--- Unverified certificates (from a server with `required = false`) and certificates that expired on a kept-open
--- connection never appear here, and [`Web.require_client_cert`] refuses them. Behind a proxy that ends TLS itself
--- (`trusted_proxy`, Serve), no request has a client certificate, so every request is refused.

local Clock = require("cosmic.clock")
local Response = require("cosmic.web.response")
local type Tls = require("cosmic.tls")
local Types = require("cosmic.web.types")

local record ClientCert
end

--- Returns the verified, unexpired client certificate for `req`. Returns nil if the request came in the clear, or if
--- the client presented no certificate, an unverified one, or an expired one.
function ClientCert.peer(req: Types.Request): Tls.Peer?
  local tls = req.raw.tls
  if tls == nil then return nil end
  local peer = tls.peer
  if peer == nil or not peer.verified or peer.not_after_ns <= Clock.now_ns() then return nil end
  return peer
end

--- See [`Web.require_client_cert`].
function ClientCert.require(accept?: function(peer: Tls.Peer): boolean): Types.Middleware
  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      local peer = ClientCert.peer(req)
      if peer == nil then return Response.problem(403, "this needs a client certificate") end
      if accept ~= nil and not accept(peer) then
        return Response.problem(403, "this client's certificate is not one admitted here")
      end
      return inner(req)
    end
  end
end

return ClientCert
