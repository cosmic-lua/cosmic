--- Who a request comes from, by every way cosmic.web identifies callers: the tailnet ([`Web.tailnet`]), an OpenID
--- Connect login ([`Web.oidc`]), a passkey ([`Web.passkeys`]), and a mutual-TLS client certificate. [`Web.who`] reads
--- them all at once. Each middleware stores its result under its key here, so reading does not require loading those
--- modules.
---
---     local who = Web.who(req)
---     local tailnet = who.tailnet
---     if tailnet ~= nil then return Web.text("hello " .. tailnet.login_name) end
--- @public

local ClientCert = require("cosmic.web.client_cert")
local type Json = require("cosmic.json")
local Request = require("cosmic.web.request")
local type Tailscale = require("cosmic.tailscale")
local type Tls = require("cosmic.tls")
local Types = require("cosmic.web.types")

local record Identity
  --- Who a request comes from on the tailnet, as [`Web.tailnet`] found it.
  record Tailnet
    --- The name a person logs in as; `tagged-devices` for a tagged node.
    login_name: string
    --- The name to show a person.
    display_name: string
    --- Where their picture is, when they have one.
    picture_url?: string
    --- The node the request came from.
    node: Tailscale.Node
    --- Whether the node is tagged, so that no person is behind it.
    tagged: boolean
    --- The capabilities the policy grants the peer on this node, mapping each name to its grant values, as in
    --- [`cosmic.tailscale.WhoIs.caps`].
    caps: {string: {Json.Value}}
  end

  --- Who logged in with an OpenID Connect provider, as [`Web.oidc`] found it.
  record Oidc
    --- The provider: the ID token's `iss`.
    issuer: string
    --- Who they are at the provider: the ID token's `sub`, which the provider never assigns to another person. Key an
    --- account by `subject` and `issuer`, never by `email`, which a person can change.
    ---
    --- While a session holds the login, [`SessionSqlite.destroy_subject`] matches `subject` alone, without `issuer`.
    --- If two providers, or a provider and passkeys, can produce the same subject text, it ends the sessions for
    --- every person with that subject.
    subject: string
    --- Their email address, when the provider gave one.
    email?: string
    --- Whether the provider has checked that the address is theirs.
    email_verified: boolean
    --- Their name, to show.
    name?: string
    --- The name they chose to be known by at the provider.
    preferred_username?: string
    --- Where their picture is.
    picture_url?: string
    --- When they logged in, in seconds since the epoch.
    logged_in_at: integer
    --- The ID token claims listed in `keep_claims`, and the ones above, as the token held them.
    claims: {string: Json.Value}
  end

  --- Who logged in with a passkey, as [`Web.passkeys`] found it.
  record Passkey
    --- The user handle of the passkey: [`User.handle`].
    user_handle: string
    --- The passkey's credential id, raw bytes.
    credential_id: string
    --- Whether the authenticator verified the user (a PIN, a fingerprint).
    user_verified: boolean
    --- When they logged in, in seconds since the epoch.
    logged_in_at: integer
  end

  --- Who a request comes from. Each field is nil if that method found no one or its middleware did not run.
  ---
  --- A login with a provider or a passkey ends the other login in the same session. Because of this, `oidc` and
  --- `passkey` are both set only when `passkey` was registered while `oidc` was logged in. They belong to the same
  --- person only if the app's `user` identifies the logged-in person. If it registers someone else, end the session
  --- first. A passkey replaces a provider login rather than acting as a second factor on top of it.
  ---
  --- The tailnet and client certificate identify who the connection comes from, who may be a different person from
  --- the one logged in.
  record Who
    --- Who [`Web.tailnet`] found on the tailnet.
    tailnet?: Tailnet
    --- Who [`Web.oidc`] found logged in.
    oidc?: Oidc
    --- Who [`Web.passkeys`] found logged in.
    passkey?: Passkey
    --- The certificate the client presented over mutual TLS, where the server verified it and it is still valid.
    client_cert?: Tls.Peer
  end
  --- Internal: the key [`Web.tailnet`] keeps its identity under.
  TAILNET: Types.Key<Tailnet>
  --- Internal: the key [`Web.oidc`] keeps its identity under.
  OIDC: Types.Key<Oidc>
  --- Internal: the key [`Web.passkeys`] keeps its identity under.
  PASSKEY: Types.Key<Passkey>
end

Identity.TAILNET = Request.key("tailnet.identity")
Identity.OIDC = Request.key("oidc.identity")
Identity.PASSKEY = Request.key("passkeys.identity")

--- Returns who `req` comes from, across all identity sources.
function Identity.who(req: Types.Request): Identity.Who
  return {
    tailnet = req:get(Identity.TAILNET),
    oidc = req:get(Identity.OIDC),
    passkey = req:get(Identity.PASSKEY),
    client_cert = ClientCert.peer(req),
  }
end

return Identity
