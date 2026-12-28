--- TLS for a server and for a client. A server presents certificates and keeps them current. A client verifies the
--- server's certificate against the roots it trusts.
---
--- A [`Tls.Certs`] holds the certificate and key pairs a source obtains, and renews them before they expire.
--- [`Net.serve`] (and so [`Server.serve`] and [`Web.serve`]) takes one as its `tls` option and serves each accepted
--- connection with the newest pairs. Connections use TLS 1.3 with a hybrid ML-KEM key exchange; TLS 1.2 and classical
--- groups are enabled only when [`CertsOptions.classical`] is set. A renewal applies to connections accepted after
--- it, while open connections keep the certificate they began with.
---
---     local certs = Tls.certs(Tls.static({ { cert = cert_pem, key = key_pem } }))
---     assert(Server.serve{
---       listeners = { Net.tcp("0.0.0.0", 443) }, tls = certs,
---       handle = function(_: Server.Request): Server.Reply return { status = 200 } end,
---     })
---
--- A source is a function that returns certificate and key pairs, so the caller chooses where they come from:
--- [`Tls.static`] for pairs in hand, [`cosmic.tailscale.Client.certs`] for the machine's `ts.net` name, or an ACME
--- client for any other. A source runs in a task of the server, so a source that waits on [`cosmic.net`] does not
--- block the server.
---
--- With more than one pair, the server offers the client those whose leaf DNS Subject Alternative Names match the
--- requested host (SNI): the name itself, or a `*.` wildcard for one label. If the client names no host, or no leaf
--- matches, the server offers every pair. The client receives the first offered pair whose key signs with an
--- algorithm it supports, so an ECDSA pair and an RSA pair for one name serve both old and new clients. Sessions are
--- never resumed; each connection makes a full handshake.
---
--- With [`CertsOptions.clients`], the server requests a client certificate and verifies it against the given roots
--- (mutual TLS). The handler reads what the client presented from the connection's `tls` ([`Info.peer`]), or from
--- [`Server.Request.tls`]. A client presents a certificate with [`ClientOptions.identity`].
---
---     local certs = Tls.certs(Tls.static({ pair }), { clients = { ca = assert(Fs.read("clients-ca.pem")) } })
---
--- A [`Tls.Client`], created by [`Tls.client`], configures a client connection via [`Net.connect`]'s `tls` option or
--- [`Net.Conn`]'s `start_tls` on an existing connection (STARTTLS). By default it trusts the same roots as
--- [`cosmic.http`] ("minimal", or every root this binary carries). It sends the requested host name (SNI) and
--- verifies that the server's certificate matches it. After the handshake, the connection's `tls` describes what the
--- server presented.
---
---     local client = assert(Tls.client({ alpn = { "http/1.1" } }))
---     local conn = assert(Net.connect(Net.tcp(address, 443), { tls = client, server_name = "example.com" }))
---     print(assert(conn:tls()).peer!.issuer)

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local type raw_tls = require("internal.cosmic.tls")

local raw = require("internal.cosmic.tls")

local NS <const> = 1000000000

--- A certificate and its key, as returned by a source. `cert` is the PEM chain, starting with the leaf followed by
--- each issuer up to (but not requiring) the root. `key` is the leaf's private key in PEM format: ECDSA (P-256,
--- P-384, P-521) or RSA.
local type Pair = raw_tls.Pair

--- What a leaf certificate says of itself, as [`Tls.leaf`] reads it.
local record Leaf
  --- The DNS names among its Subject Alternative Names.
  names: {string}
  --- When it becomes valid, in [`Clock.now_ns`]'s nanoseconds: 0 for a
  --- date before 1970, and the last second they hold (in 2262) for one after it.
  not_before_ns: integer
  --- When it stops being valid, the same.
  not_after_ns: integer
end

--- Obtains certificate and key pairs. The server calls it on startup, on retries of the first load
--- ([`CertsOptions.again`]), and as pairs near expiry. `min_validity_ns` is how long the leaves must remain valid, or
--- nil until a load succeeds or when no renewal is due and only missing pairs are requested. A source that keeps
--- certificates of its own renews any that expire sooner. Returns 1 to 64 pairs, or nil and a [`Failure`].
local type Source = function(min_validity_ns?: integer): ({Pair}) | (nil, Failure)

--- Which clients a server asks for a certificate, as
--- [`CertsOptions.clients`] says.
local record Clients
  --- The roots a client's certificate must lead to, PEM: a private CA's,
  --- most often. No other root is trusted for a client.
  ca: string
  --- When false, the server accepts a client that presents no certificate or one that does not verify; [`Info.peer`]
  --- is then nil or not `verified`. Defaults to true, which refuses such a client in the handshake.
  required?: boolean
end

--- What [`Tls.certs`] takes.
local record CertsOptions
  --- The protocols offered by ALPN, at most 8, each 1 to 255 bytes; nil
  --- for none, which leaves a client to speak the one it would without.
  alpn?: {string}
  --- How long to wait after a load fails before the next try, doubled
  --- after each failure up to an hour (1 minute).
  retry_ns?: integer
  --- Called when the server's first load fails. Return true to retry when a later load may succeed (such as a CA
  --- timeout); the server listens meanwhile with nothing to serve yet. Return false to stop the server with the
  --- failure. When nil, the server always stops. Renewals are always retried.
  again?: function(): boolean
  --- Called after each load that returned pairs. Returns why the source lacks other pairs it should have (for
  --- example, one name's CA failed), or nil if none are missing. The returned pairs are served meanwhile, the reason
  --- is reported, and the source is called again after `retry_ns` as after a failure.
  lacking?: function(): string?
  --- Asks each client for a certificate, and verifies it (mutual TLS):
  --- see [`Clients`]. Nil to ask for none.
  clients?: Clients
  --- When true, serves clients that do not offer a hybrid ML-KEM key exchange, including over TLS 1.2. Such sessions
  --- use classical key exchange, so a recording can be decrypted by a future quantum computer. Defaults to false,
  --- refusing those clients in the handshake with an error that names this option.
  classical?: boolean
end

--- How far ahead of this clock a leaf's start may be and still load. A CA that does not backdate (Pebble) issues
--- leaves valid from the second it signs, so a server with a slow clock would refuse them at first, even though a
--- client with an accurate clock accepts them. Five minutes is the clock skew Kerberos allows by default.
local NOT_BEFORE_LEEWAY_NS <const> = Clock.minutes(5)

--- The longest wait between tries, however many fail.
local RETRY_MOST_NS <const> = Clock.hours(1)

--- The longest one wait for a renewal lasts before it looks at the wall
--- clock again, which can jump while the process sleeps.
local WAIT_MOST_NS <const> = Clock.hours(1)

--- Returns `seconds` after the epoch in nanoseconds, clamped between 1970 and the maximum integer. A certificate date
--- can be any year up to 9999, and 9999 means it does not expire (RFC 5280 section 4.1.2.5).
local function moment(seconds: integer): integer
  return math.max(0, math.min(seconds, math.maxinteger // NS)) * NS
end

--- Returns the details of the first certificate in the PEM chain `pem`.
local function leaf_of(pem: string): Leaf?, string
  local leaf, why = raw.leaf(pem)
  if leaf == nil then return nil, why end
  return { names = leaf.names, not_before_ns = moment(leaf.not_before), not_after_ns = moment(leaf.not_after) }, ""
end

--- The pairs a server presents from a source, kept current. See [`cosmic.tls`]. Created by [`Tls.certs`].
local class Certs
  --- Internal: what obtains the pairs. No caller reads it.
  source: Source
  --- Internal: the protocols ALPN offers. No caller reads them.
  alpn?: {string}
  --- Internal: the first wait after a failed load. No caller reads it.
  retry_ns: integer
  --- Internal: [`CertsOptions.again`]. No caller reads it.
  again?: function(): boolean
  --- Internal: the clients asked for a certificate. No caller reads it.
  clients?: Clients
  --- Internal: whether a client with a classical key exchange is
  --- served. No caller reads it.
  classical: boolean
  --- Internal: the newest configuration, once one is loaded.
  mut current?: raw_tls.Config
  --- Internal: [`CertsOptions.lacking`]. No caller reads it.
  lacking?: function(): string?
  --- Internal: what `lacking` said after the last load; nil for none.
  mut lacks?: string
  --- Internal: the leaves of the newest pairs, in their order.
  mut held: {Leaf}
  --- Internal: when the next renewal is due, in [`Clock.now_ns`]'s
  --- nanoseconds.
  mut due_ns: integer
  --- Internal: how long the newest leaf with the shortest life lasts.
  mut life_ns: integer
  --- Internal: the clock a load reads, [`Clock.now_ns`]; a test sets
  --- another.
  mut now_ns: function(): integer

  --- Obtains the pairs from the source now, passing `min_validity_ns`, and serves them to every later connection.
  --- Returns true, or nil and a failure while keeping the previous pairs. Fails if the source fails or raises (the
  --- raised value is the failure reason), or returns no pair, an unreadable certificate or key, a key that does not
  --- match its certificate, or a leaf that is expired or starts more than 5 minutes from now. Leaf names are not
  --- checked here; a client is offered a pair by those names, as [`cosmic.tls`] says.
  function load(self, min_validity_ns?: integer): (true) | (nil, Failure)
    local ran, obtained, why = pcall(self.source, min_validity_ns)
    if not ran then return nil, Failure.new("tls: the source raised: " .. tostring(obtained)) end
    if obtained == nil then return nil, why end
    if #obtained == 0 then return nil, Failure.new("tls: the source returned no pair") end
    if #obtained > 64 then
      return nil, Failure.new("tls: the source returned more than 64 pairs")
    end
    local leaves: mut {Leaf} = {}
    local now = self.now_ns()
    local due = math.maxinteger
    local life = math.maxinteger
    for i, pair in ipairs(obtained) do
      local leaf, bad = leaf_of(pair.cert)
      if leaf == nil then return nil, Failure.new("tls: pair " .. tostring(i) .. ": " .. bad) end
      if leaf.not_after_ns <= now then
        return nil, Failure.new("tls: pair " .. tostring(i) .. "'s certificate has expired")
      end
      if leaf.not_before_ns > now + NOT_BEFORE_LEEWAY_NS then
        return nil, Failure.new("tls: pair " .. tostring(i) .. "'s certificate is not valid yet")
      end
      leaves[i] = leaf
      local span = math.max(leaf.not_after_ns - leaf.not_before_ns, 0)
      -- A third of its life before it ends, as Let's Encrypt and
      -- tailscaled renew.
      due = math.min(due, leaf.not_after_ns - span // 3)
      life = math.min(life, span)
    end
    local clients = self.clients
    local config, refused = raw.config(obtained, self.alpn, clients and clients.ca,
      clients ~= nil and clients.required ~= false, self.classical)
    if config == nil then return nil, Failure.new(refused) end
    self.current = config
    self.held = leaves
    self.due_ns = due
    self.life_ns = life
    local lacking = self.lacking
    self.lacks = if lacking ~= nil then lacking() else nil end
    return true
  end

  --- Returns the leaves of the pairs served now, in the order the source gave them. Empty before the first load.
  function leaves(self): {Leaf}
    return self.held
  end

  --- Returns when the next renewal is due, in [`Clock.now_ns`] nanoseconds, or nil before the first load.
  function renews_at(self): integer?
    if self.current == nil then return nil end
    return self.due_ns
  end

  --- Internal: the configuration a new connection takes; nil before the
  --- first load. [`Net.serve`] reads it.
  function config(self): raw_tls.Config?
    return self.current
  end

  --- Internal: whether a server whose first load just failed tries
  --- again.
  function tries_again(self): boolean
    local again = self.again
    return again ~= nil and again()
  end

  --- Internal: loads the first pairs, retrying while `again` returns true. Each failure goes to `report`, and retries
  --- wait `retry_ns`, doubling after each failure. Returns true once loaded, or nil and a failure if a load fails for
  --- good, `stopping` returns true, or a wait is cancelled. [`Net.serve`] runs it.
  function begin(self, report: function(trouble: string), stopping: function(): boolean): (true) | (nil, Failure)
    local retry = self.retry_ns
    local waits = false
    while not stopping() do
      if waits then
        local waited, _ = Clock.sleep(retry)
        if not waited then break end
        retry = math.min(retry * 2, RETRY_MOST_NS)
      end
      local loaded, why = self:load()
      if loaded then return true end
      if stopping() or not self:tries_again() then return nil, why end
      report(tostring(why))
      waits = true
    end
    return nil, Failure.new("tls: stopped before a certificate was loaded")
  end

  --- Loads pairs if none are loaded, then renews them as they come due until `stopping` returns true or a wait is
  --- cancelled. Runs in a [`Poll.run`] task for the lifetime of a server. Each renewal asks the source for leaves
  --- valid for at least half the lifetime of the current ones, so a source with its own store renews too. On failure,
  --- reports the error to `report`, keeps serving the previous pairs, and retries after `retry_ns`, doubling after
  --- each failure. If the source returns leaves that are already due, serves them, reports once, and retries the same
  --- way. If the source lacks some pairs ([`CertsOptions.lacking`]), retries the same way and reports each time.
  function keep(self, report: function(trouble: string), stopping: function(): boolean)
    local retry = self.retry_ns
    -- Set while each load returns leaves already due, so that is
    -- reported once, not at every retry: a source that renews nothing
    -- ([`Tls.static`]) does so for the last third of its leaves' life.
    local stale = false
    while not stopping() do
      local lacks = self.lacks
      if lacks ~= nil then
        report(lacks)
        local waited, _ = Clock.sleep(retry)
        if not waited then return end
        retry = math.min(retry * 2, RETRY_MOST_NS)
      end
      local wait = if lacks ~= nil then 0
        else math.min(math.max(self.due_ns - Clock.now_ns(), 0), WAIT_MOST_NS) end
      if stopping() then return end
      if wait > 0 then
        local waited, _ = Clock.sleep(wait)
        if not waited then return end
      else
        -- When loading only for lacking pairs (not because renewal is due), current leaves stay as they are.
        local due = self.due_ns <= Clock.now_ns()
        local ok, why = self:load(if due and self.life_ns > 0 then self.life_ns // 2 else nil end)
        if stopping() then return end
        if self.lacks ~= nil then
          -- A load that failed leaves what was lacking so: that is
          -- reported and waited on as the loop begins again.
          if not ok then report(tostring(why)) end
          stale = false
        elseif ok and self.due_ns > Clock.now_ns() then
          retry = self.retry_ns
          stale = false
        else
          -- Wait before retrying when the source returns leaves already due, instead of polling immediately without
          -- end.
          if not ok then
            report(tostring(why))
          elseif not stale then
            stale = true
            report("tls: the source returned certificates already due for renewal; serving them, and asking again")
          end
          local waited, _ = Clock.sleep(retry)
          if not waited then return end
          retry = math.min(retry * 2, RETRY_MOST_NS)
        end
      end
    end
  end
end

--- Details of the peer's certificate, exposed by [`Info.peer`].
local record Peer
  --- The subject distinguished name formatted by the TLS stack (`CN=example.com, O=Example`), or "" if unavailable.
  subject: string
  --- The issuer distinguished name, formatted like `subject`.
  issuer: string
  --- Its serial number, as colon-separated hex bytes (`01:A2:...`).
  serial: string
  --- The DNS names among its Subject Alternative Names.
  names: {string}
  --- The IP addresses among them, as text (`127.0.0.1`, `::1`).
  addresses: {string}
  --- The URIs among them: a SPIFFE ID is one.
  uris: {string}
  --- The email addresses among them.
  emails: {string}
  --- When the certificate becomes valid, in [`Clock.now_ns`] nanoseconds. Clamped to 0 for dates before 1970 and to
  --- the maximum representable second (in 2262) for dates after it.
  not_before_ns: integer
  --- When it stops being valid, the same.
  not_after_ns: integer
  --- Whether the certificate chain passed verification against the local side's trusted roots. False when
  --- verification is disabled.
  verified: boolean
  --- The certificate, DER.
  der: string
  --- The SHA-256 of `der`, lower-case hex.
  sha256: string
  --- The public key pin in the format accepted by [`ClientOptions.pin`] and [`cosmic.http`]'s `opts.pin`: `sha256//`
  --- followed by the base64-encoded SHA-256 of the SubjectPublicKeyInfo.
  pin: string
end

--- What a connection's handshake settled: see [`Net.Conn`]'s `tls`.
local record Info
  --- "TLSv1.3", or "TLSv1.2" when `classical` is enabled.
  version: string
  --- The cipher suite the handshake agreed on, such as
  --- "TLS_AES_256_GCM_SHA384": always a 256-bit cipher, as neither end
  --- offers AES-128.
  cipher?: string
  --- The key exchange group the handshake agreed on, such as "X25519MLKEM768" (post-quantum ML-KEM combined with
  --- X25519). Always a hybrid group unless `classical` is enabled; nil if none was agreed on.
  group?: string
  --- The protocol ALPN chose; nil where none was.
  alpn?: string
  --- On a server, the SNI host name the client requested, or nil if none was sent or it contains an invalid host name
  --- byte. On a client, the name the server was verified against.
  server_name?: string
  --- The peer's certificate (the server's certificate on a client). Nil if the peer presented none, such as a client
  --- connecting to a server that does not request one.
  peer?: Peer
end

--- Options for [`Tls.client`]. If `roots`, `ca`, and `pin` are all omitted, the client uses the same default trust
--- settings as [`cosmic.http`].
local record ClientOptions
  --- The CA roots to trust, as in [`cosmic.http`]'s `opts.roots`: "minimal", "mozilla", "none", or a list of SHA-256
  --- digests of roots carried by this binary. Defaults to [`Http.default_roots`] when nil. Certificates from
  --- `$SSL_CERT_FILE` are also trusted, except when `roots` is "none".
  roots?: string | {string}
  --- Additional certificates to trust besides `roots`, in PEM or single-certificate DER format. Pass a private CA
  --- root here with `roots = "none"` to trust only that CA. With `roots = "none"`, Mozilla's distrust dates and
  --- OneCRL (which come with the carried roots) are not applied.
  ca?: string
  --- One or more public key pins in the format of [`Peer.pin`]. The server's key must match one of them in addition
  --- to chain verification. Use [`Http.public_key_pin`] to compute a pin from a certificate.
  pin?: string | {string}
  --- Set to false to skip certificate chain and host name verification; `pin` is still enforced. Defaults to true.
  verify?: boolean
  --- The protocols offered by ALPN, at most 8, each 1 to 255 bytes, in
  --- the order preferred; nil for none.
  alpn?: {string}
  --- A certificate and its key to present to a server that asks for
  --- one (mutual TLS); nil for none.
  identity?: Pair
  --- Set to true to allow servers without hybrid ML-KEM key exchange, including TLS 1.2. Classical key exchange
  --- leaves recorded sessions vulnerable to future quantum computers. Defaults to false, which fails such handshakes
  --- with an error naming this option.
  classical?: boolean
end

--- Converts a raw TLS peer certificate to a [`Peer`].
local function peer_of(raw_peer: raw_tls.Peer): Peer
  return {
    subject = raw_peer.subject, issuer = raw_peer.issuer, serial = raw_peer.serial,
    names = raw_peer.names, addresses = raw_peer.addresses, uris = raw_peer.uris, emails = raw_peer.emails,
    not_before_ns = moment(raw_peer.not_before), not_after_ns = moment(raw_peer.not_after),
    verified = raw_peer.verified, der = raw_peer.der, sha256 = Hash.hex_sha256(raw_peer.der),
    pin = "sha256//" .. Codec.base64(Hash.sha256(raw_peer.public_key)),
  }
end

--- Returns `pin` as a set of pins. Raises at the caller of [`Tls.client`] if any pin has the wrong format.
local function pins_of(pin: (string | {string})?): {string: boolean}?
  if pin == nil then return nil end
  local listed: {string}
  if pin is string then
    listed = { pin }
  else
    listed = pin
  end
  if #listed == 0 then error("tls: opts.pin must hold a pin", 3) end
  local set: mut {string: boolean} = {}
  for i, one in ipairs(listed) do
    if type(one) ~= "string" or #one ~= 52 or not one:match("^sha256//[%w+/]+=$") then
      error(("tls: opts.pin[%d] must be sha256// and the base64 of 32 bytes, as Peer.pin words one"):format(i), 3)
    end
    set[one] = true
  end
  return set
end

--- A reusable client configuration holding parsed trusted roots and verification rules. Created by [`Tls.client`],
--- one instance can serve any number of connections, each with its own session.
local class Client
  --- Internal: the configuration each session is made of. No caller reads it.
  config: raw_tls.Config
  --- Internal: whether a chain and a name are verified.
  verify: boolean
  --- Internal: the pins a server's key must be among; nil for none.
  pins?: {string: boolean}
  --- Internal: whether every root the binary carries is trusted.
  every: boolean

  --- Internal: creates a client session for `server_name` over socket `fd`, or in memory if `fd` is false. Returns
  --- nil and a failure if the session cannot be created. Called by [`Net.Conn`]'s `start_tls`.
  function session(self, fd: integer | boolean, server_name?: string): (raw_tls.Session) | (nil, Failure)
    if self.verify and server_name == nil then
      return nil, Failure.new("tls: a client that verifies needs a server name to verify against")
    end
    if server_name ~= nil and (#server_name < 1 or #server_name > 255 or server_name:find("%z") ~= nil) then
      return nil, Failure.new("tls: a server name is 1 to 255 bytes, with no NUL")
    end
    -- One that starts with a dot would verify against a certificate of
    -- any name under it.
    if server_name ~= nil and (server_name:sub(1, 1) == "." or server_name:find("..", 1, true) ~= nil) then
      return nil, Failure.new("tls: a server name has no empty label: it starts with no dot and holds no two together")
    end
    local made, why = raw.session(self.config, fd, server_name)
    if made == nil then return nil, Failure.new(why) end
    return made
  end

  --- Internal: returns advice for a failed handshake message `trouble` when the chain is not signed by a trusted
  --- root, or "" otherwise.
  function advice(self, trouble: string): string
    if not self.verify or trouble:find("not correctly signed by the trusted CA", 1, true) == nil then
      return ""
    end
    if self.every then
      return "the CA roots this binary carries may not include this peer's: opts.ca or $SSL_CERT_FILE names more " ..
        "to trust, and `cosmic pack <this program> -o <copy> --refresh cacert` writes a copy with newer ones"
    end
    return "the roots this client trusts do not include this peer's: COSMIC_CA_ROOTS=mozilla or opts.roots = \"mozilla\" " ..
      "trusts every root this binary carries, and opts.ca or $SSL_CERT_FILE one more"
  end

  --- Internal: returns true if the finished handshake `info` matches the configured pins, or nil and a failure
  --- otherwise.
  function accepts(self, info: Info): (true) | (nil, Failure)
    local pins = self.pins
    if pins == nil then return true end
    local peer = info.peer
    if peer == nil then
      return nil, Failure.new("tls: the server presented no certificate to hold to the pin")
    end
    if pins[peer.pin] ~= true then
      return nil, Failure.new("tls: the server's key is none of the pinned ones: it is " .. peer.pin)
    end
    return true
  end
end

local record Tls
  type Pair = Pair
  type Leaf = Leaf
  type Source = Source
  type CertsOptions = CertsOptions
  type Clients = Clients
  type Certs = Certs
  type Info = Info
  type Peer = Peer
  type ClientOptions = ClientOptions
  type Client = Client
end

--- Returns the handshake result for `session` as an [`Info`]. Meaningful only after the handshake completes. Used by
--- [`Net.Conn`]'s `tls`.
function Tls.info(session: raw_tls.Session): Info
  local got = session:info()
  local raw_peer = got.peer
  return {
    version = got.version, cipher = got.cipher, group = got.group, alpn = got.alpn, server_name = got.server_name,
    peer = if raw_peer ~= nil then peer_of(raw_peer) else nil end,
  }
end

--- A client that trusts what `opts` chooses: see [`ClientOptions`]. Nil
--- and a [`Failure`] where the roots cannot be had (the binary carries none, or
--- `ca` holds what the TLS stack cannot read), or `identity` cannot be
--- read or its key is not its certificate's. Raises on options of the
--- wrong shape, naming them, and on `verify = false` with `roots` or `ca`.
---
---     local client = assert(Tls.client({ roots = "none", ca = assert(Fs.read("ca.pem")) }))
function Tls.client(opts?: ClientOptions): (Client) | (nil, Failure)
  local o: ClientOptions = opts or {}
  local alpn = o.alpn
  if alpn ~= nil then
    if #alpn > 8 then error("tls: opts.alpn takes at most 8 protocols", 2) end
    for _, name in ipairs(alpn) do
      if type(name) ~= "string" or #name < 1 or #name > 255 then
        error("tls: an ALPN protocol is a string of 1 to 255 bytes", 2)
      end
    end
  end
  local verify = o.verify ~= false
  if not verify and (o.roots ~= nil or o.ca ~= nil) then
    error("tls: opts.roots and opts.ca choose what to verify against; do not set verify = false", 2)
  end
  local pins = pins_of(o.pin)
  local roots: string | boolean = false
  local every = false
  if verify then
    -- Required here, so a program that only serves loads none of the
    -- trust store.
    local Trust = require("internal.cosmic.trust")
    local chosen, untold = Trust.chosen(o.roots, o.ca, "tls", 2)
    if untold ~= "" then return nil, Failure.new(untold) end
    every = chosen == nil or chosen.all
    local pem, why = Trust.pem(chosen or Trust.everything(), "tls")
    if pem == nil then return nil, Failure.new(why) end
    roots = pem
  end
  local config, refused = raw.client(roots, alpn, o.identity, o.classical == true)
  if config == nil then return nil, Failure.new(refused) end
  local client: Client = { config = config, verify = verify, pins = pins, every = every }
  return client
end

--- Returns the details of the first certificate in the PEM chain `pem`, or nil and a [`Failure`] if it cannot be
--- read.
---
---     local leaf = assert(Tls.leaf(pair.cert))
---     print(leaf.names[1], (leaf.not_after_ns - Clock.now_ns()) // Clock.hours(24), "days left")
function Tls.leaf(pem: string): (Leaf) | (nil, Failure)
  local leaf, why = leaf_of(pem)
  if leaf == nil then return nil, Failure.new(why) end
  return leaf
end

--- Returns a source that always returns the pairs `held`, for certificates the program already holds. Renewing them
--- requires a new program.
function Tls.static(held: {Pair}): Source
  return function(_?: integer): ({Pair}) | (nil, Failure)
    if #held == 0 then return nil, Failure.new("tls: static holds no pair") end
    return held
  end
end

--- Returns certificates obtained from `source` and kept current for a server's `tls`. Nothing is obtained until a
--- server starts or [`Certs.load`] is called. Raises if an option is out of range.
---
---     local certs = Tls.certs(Tls.static({ pair }), { alpn = { "http/1.1" } })
function Tls.certs(source: Source, opts?: CertsOptions): Certs
  local o: CertsOptions = opts or {}
  local alpn = o.alpn
  if alpn ~= nil then
    if #alpn > 8 then error("tls: alpn takes at most 8 protocols", 2) end
    for _, name in ipairs(alpn) do
      if #name < 1 or #name > 255 then error("tls: an ALPN protocol is 1 to 255 bytes", 2) end
    end
  end
  local retry = o.retry_ns or Clock.minutes(1)
  if retry < 1 then error("tls: retry_ns must be at least 1", 2) end
  local clients = o.clients
  if clients ~= nil and (type(clients.ca) ~= "string" or clients.ca == "") then
    error("tls: opts.clients.ca must be the PEM roots a client's certificate leads to", 2)
  end
  local certs: Certs = {
    source = source, alpn = alpn, retry_ns = retry, again = o.again, clients = o.clients, classical = o.classical == true,
    lacking = o.lacking, current = nil, lacks = nil, held = {},
    due_ns = 0, life_ns = 0, now_ns = Clock.now_ns,
  }
  return certs
end

return Tls
