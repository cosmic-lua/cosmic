--- What a Tailscale node's status holds, and what can be asked for it,
--- apart from the client that asks: [`cosmic.tailscale`]'s client is a
--- [`node.Source`], and its `status` returns a [`node.Status`]. A
--- module that reads a status, such as the sandbox's for its tailnet targets, takes
--- a source and requires only this, not the client with its HTTP, TLS and
--- JSON. [`node.service_name_ok`] checks a Tailscale Service's name.
--- @public

local type Failure = require("cosmic.failure")
local type Stream = require("cosmic.stream")

local record node
  --- A user of the tailnet, as the control server names them.
  record User
    --- The user's numeric id, unique in the tailnet.
    id: integer
    --- The name a person logs in as: `will@example.com`, or
    --- `tagged-devices` for the owner of every tagged node.
    login_name: string
    --- The name to show a person.
    display_name: string
    --- Where their picture is, when they have one.
    picture_url?: string
  end

  --- A peer of this node, or the node itself, as a status lists it.
  record Peer
    --- The node's stable id.
    id: string
    --- Its host name, as the machine reports it.
    host_name: string
    --- Its MagicDNS name, with no final dot.
    dns_name: string
    --- Its operating system, as the machine reports it.
    os: string
    --- The id of the user that owns it ([`User.id`]).
    user_id: integer
    --- Its tailnet addresses.
    addresses: {string}
    --- Its ACL tags (`tag:server`).
    tags: {string}
    --- Whether the node is connected to the control server.
    online: boolean
    --- Whether traffic has passed with it lately.
    active: boolean
    --- Whether this node uses it as its exit node.
    exit_node: boolean
    --- Whether it offers to be an exit node, and may.
    exit_node_option: boolean
    --- The DERP region that relays to it, when one does; "" where none.
    relay: string
    --- The address traffic goes to directly, when it does; "" where not.
    direct: string
    --- When it was last seen by the control server, RFC 3339, while offline.
    last_seen?: string
    --- When its key expires, RFC 3339; nil where it never does.
    key_expiry?: string
    --- When its last WireGuard handshake with this node completed, RFC
    --- 3339; nil before one has, and for the node itself.
    last_handshake?: string
    --- Bytes of WireGuard datagrams received from it; nil for the node
    --- itself, and where the source does not count them.
    rx_bytes?: integer
    --- Bytes of WireGuard datagrams sent to it; nil as for `rx_bytes`.
    tx_bytes?: integer
  end

  --- The node's status: what a [`Source`] returns.
  record Status
    --- The daemon's version.
    version: string
    --- "Running", "Stopped", "NeedsLogin", "NeedsMachineAuth",
    --- "Starting" or "NoState": the daemon's own word, passed on.
    backend_state: string
    --- Where a person goes to log the node in, while it needs one.
    auth_url?: string
    --- This node's own entry; nil before it has logged in.
    self?: Peer
    --- This node's tailnet addresses.
    addresses: {string}
    --- What the daemon finds wrong, a sentence each.
    health: {string}
    --- The tailnet's name, as the admin console shows it; "" before login.
    tailnet: string
    --- The suffix of every MagicDNS name: `tail1234.ts.net`.
    magic_dns_suffix: string
    --- Whether MagicDNS resolves names on this node.
    magic_dns: boolean
    --- The names the node can get a certificate for.
    cert_domains: {string}
    --- Every peer, by `dns_name` and then `id`.
    peers: {Peer}
    --- The users of `self` and every peer, by [`User.id`]; those who
    --- shared a peer into the tailnet may be here too.
    users: {integer: User}
  end

  --- What can be asked for a node's status: [`cosmic.tailscale`]'s
  --- client, or a stand-in a test makes.
  interface Source
    --- The node's status, or nil and a Failure.
    status: function(Source): (Status) | (nil, Failure)
  end

  --- A node that also connects over the tailnet itself, with no
  --- tailscaled: a [`cosmic.tailnet`] node. [`Child.start`] routes a
  --- policy's tailnet `connect` targets through one.
  interface Dialer is Source
    --- Connects to `host` (a numeric address or a MagicDNS name) at
    --- `port` over the tailnet, waiting at most `timeout_ns` to connect
    --- and then for each read and write: the connection as a
    --- [`Stream.Duplex`], so that this module and its takers require no
    --- network. Nil and a Failure when it cannot.
    dial_duplex: function(Dialer, host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
  end
end

--- Whether `name` is a Tailscale Service's name: `svc:` and a DNS label
--- of 1 to 63 ASCII letters, digits and hyphens, with no hyphen first or
--- last (`svc:hub`), as Go's `tailcfg.ServiceName.Validate` takes it.
function node.service_name_ok(name: string): boolean
  if type(name) ~= "string" then return false end
  local label = name:match("^svc:(.*)$")
  if label == nil or #label < 1 or #label > 63 then return false end
  return label:find("^[A-Za-z0-9-]+$") ~= nil and label:sub(1, 1) ~= "-" and label:sub(-1) ~= "-"
end

return node
