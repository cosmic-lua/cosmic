--- TLS for a server and for a client. A server presents
--- certificates, kept current; a client verifies the server's against
--- the roots it trusts.
---
--- A
--- [`Tls.Certs`] holds the pairs of certificate and key a source
--- obtains, and obtains them again before they expire. [`Net.serve`]
--- (and so [`Server.serve`] and [`Web.serve`]) takes one as its
--- `tls`, and serves each connection it accepts over TLS 1.3 with a
--- hybrid ML-KEM key exchange (TLS 1.2 and classical groups too, only
--- where [`CertsOptions.classical`] says so), with the newest pairs: a
--- renewal reaches the connections accepted after it, and those
--- already open keep what they began with.
---
---     local certs = Tls.certs(Tls.static({ { cert = cert_pem, key = key_pem } }))
---     assert(Server.serve{
---       listeners = { Net.tcp("0.0.0.0", 443) }, tls = certs,
---       handle = function(_: Server.Request): Server.Reply return { status = 200 } end,
---     })
---
--- A source is a function that returns the pairs, so where they come
--- from is the caller's: [`Tls.static`] for pairs in hand,
--- [`cosmic.tailscale.Client.certs`] for the machine's `ts.net`
--- name, an ACME client for any other. A source is called in a task of
--- the server's run, so one that waits on [`cosmic.net`] lets the
--- server go on meanwhile.
---
--- With more than one pair, a client is offered those whose leaves
--- name, among their DNS Subject Alternative Names, the host it asked
--- for (SNI): the name itself, or a `*.` wildcard for one label. A
--- client that names no host, or one no leaf names, is offered every
--- pair. It is served the first offered whose key signs by an algorithm
--- it takes, so an ECDSA and an RSA pair for one name serve old clients
--- and new alike. No session is resumed: each connection makes a full
--- handshake.
---
--- With [`CertsOptions.clients`], a server asks each client for a
--- certificate and verifies it against the roots given (mutual TLS):
--- the handler reads what the client presented from the connection's
--- `tls` ([`Info.peer`]), and [`Server.Request.tls`] with it. A client
--- presents one with [`ClientOptions.identity`].
---
---     local certs = Tls.certs(Tls.static({ pair }), { clients = { ca = assert(Fs.read("clients-ca.pem")) } })
---
--- A [`Tls.Client`], made by [`Tls.client`], is what a client connects
--- with: [`Net.connect`]'s `tls`, or [`Net.Conn`]'s `start_tls` on a
--- connection already made (STARTTLS). It trusts the roots
--- [`cosmic.http`] does by default -- "minimal", or every root this
--- binary carries -- and verifies that the server's certificate names
--- the host asked for, which it also sends (SNI). After the handshake
--- the connection's `tls` says what the server presented.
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

--- A certificate and its key, as a source returns them: `cert`, the
--- chain, PEM, the leaf first and then each certificate up to, but not
--- needing, the root; and `key`, the leaf's private key, PEM: ECDSA
--- (P-256, P-384, P-521) or RSA.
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

--- What obtains the pairs: called as a server starts, again while the
--- first load is tried again ([`CertsOptions.again`]), and as they near
--- expiry, with how long the leaves must still be valid for (nil until
--- a load succeeds, and where none is due and only those the source
--- lacks are asked for): a source that keeps certificates
--- of its own renews one that expires sooner. It returns 1 to 64 pairs,
--- or nil and a [`Failure`] that says why.
local type Source = function(min_validity_ns?: integer): ({Pair}) | (nil, Failure)

--- Which clients a server asks for a certificate, as
--- [`CertsOptions.clients`] says.
local record Clients
  --- The roots a client's certificate must lead to, PEM: a private CA's,
  --- most often. No other root is trusted for a client.
  ca: string
  --- False to serve a client that presents no certificate, or one that
  --- does not verify, its [`Info.peer`] then nil or not `verified`; true
  --- by default, which refuses it in the handshake.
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
  --- Asked once a server's first load has failed: true to try again,
  --- where a later load may succeed (a CA that timed out), the server
  --- listening meanwhile with nothing to serve yet; false to end the
  --- server with why. Nil ends it always. A renewal is always tried
  --- again.
  again?: function(): boolean
  --- Asked after each load that got pairs: why the source lacks others
  --- it should have (one name's CA failed, say), or nil where it lacks
  --- none. Those it got are served meanwhile, the why is reported, and
  --- the source is asked again after `retry_ns` as after a failure.
  lacking?: function(): string?
  --- Asks each client for a certificate, and verifies it (mutual TLS):
  --- see [`Clients`]. Nil to ask for none.
  clients?: Clients
  --- True to serve a client that offers no hybrid ML-KEM key exchange,
  --- over TLS 1.2 too: its key exchange is classical, so a recording of
  --- the session is open to a future quantum computer. False by default,
  --- which refuses such a client in the handshake, its error naming this
  --- option.
  classical?: boolean
end

--- How far ahead of this clock a leaf's start may be and still load. A
--- CA that does not backdate (Pebble) issues a leaf valid from the
--- second it signs, which a server whose clock runs behind would refuse
--- for a while after; a client with a right clock takes the leaf. Five
--- minutes is the clock skew Kerberos allows by default.
local NOT_BEFORE_LEEWAY_NS <const> = Clock.minutes(5)

--- The longest wait between tries, however many fail.
local RETRY_MOST_NS <const> = Clock.hours(1)

--- The longest one wait for a renewal lasts before it looks at the wall
--- clock again, which can jump while the process sleeps.
local WAIT_MOST_NS <const> = Clock.hours(1)

--- `seconds` after the epoch in nanoseconds, held to what an integer holds and to 1970: a certificate's date is one of any
--- year up to 9999, and 9999 itself says that it does not end (RFC 5280 section 4.1.2.5).
local function moment(seconds: integer): integer
  return math.max(0, math.min(seconds, math.maxinteger // NS)) * NS
end

--- What the first certificate of the PEM chain `pem` says of itself.
local function leaf_of(pem: string): Leaf?, string
  local leaf, why = raw.leaf(pem)
  if leaf == nil then return nil, why end
  return { names = leaf.names, not_before_ns = moment(leaf.not_before), not_after_ns = moment(leaf.not_after) }, ""
end

--- The pairs a server presents, from a source, kept current: see
--- [`cosmic.tls`]. A class, made by [`Tls.certs`].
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

  --- Obtains the pairs from the source now and serves them to every
  --- connection after, with `min_validity_ns` given to the source. True,
  --- or nil and why, the pairs before kept: a source that fails or
  --- raises (what it raised is the why), or returns no pair, a pair whose certificate or key cannot be read,
  --- a key that is not its certificate's, or a leaf already expired or
  --- one that starts more than 5 minutes from now. The names a leaf holds are not checked here: a
  --- client is offered a pair by them, as [`cosmic.tls`] says.
  function load(self, min_validity_ns?: integer): (true) | (nil, Failure)
    local ran, obtained, why = pcall(self.source, min_validity_ns)
    if not ran then return nil, Failure.new("tls: the source raised: " .. tostring(obtained)) end
    if obtained == nil then return nil, why end
    if #obtained == 0 then return nil, Failure.new("tls: the source answered no pair") end
    if #obtained > 64 then
      return nil, Failure.new("tls: the source answered more than 64 pairs")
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

  --- The leaves of the pairs served now, in the order the source gave
  --- them; empty before the first load.
  function leaves(self): {Leaf}
    return self.held
  end

  --- When the next renewal is due, in [`Clock.now_ns`]'s nanoseconds;
  --- nil before the first load.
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

  --- Internal: loads the first pairs, trying again while `again` says
  --- to: after `retry_ns`, doubled after each failure, which goes to
  --- `report`. True once loaded; nil and why where a load
  --- fails for good, `stopping` says to stop, or a wait is cancelled. [`Net.serve`] runs it.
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

  --- Loads the pairs where none are, then renews them as they come due, until `stopping` says to stop
  --- or a wait is cancelled, in a task of [`Poll.run`]: a server runs
  --- this for its run. Each renewal asks the source for leaves valid
  --- for at least half the life of those it holds, so a source with a
  --- store of its own renews too. A failure goes to `report` and is
  --- tried again after `retry_ns`, doubled after each, the pairs before
  --- served meanwhile. Leaves the source returns already due are served
  --- and asked for again the same way, reported once. Where the
  --- source lacks some ([`CertsOptions.lacking`]), the rest are asked for
  --- the same way, reported each time.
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
        -- Leaves asked for only beside those lacking, not due, stay as they are.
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
          -- A source that returned leaves already due is tried again
          -- later too, so it is not asked again at once, without end.
          if not ok then
            report(tostring(why))
          elseif not stale then
            stale = true
            report("tls: the source answered certificates already due for renewal; serving them, and asking again")
          end
          local waited, _ = Clock.sleep(retry)
          if not waited then return end
          retry = math.min(retry * 2, RETRY_MOST_NS)
        end
      end
    end
  end
end

--- What the peer's certificate says of itself, as a connection's
--- [`Info.peer`] gives it.
local record Peer
  --- Its subject, as the TLS stack words a distinguished name:
  --- `CN=example.com, O=Example`; "" where it cannot.
  subject: string
  --- Its issuer, worded as `subject` is.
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
  --- When it becomes valid, in [`Clock.now_ns`]'s nanoseconds: 0 for a
  --- date before 1970, and the last second they hold (in 2262) for one after it.
  not_before_ns: integer
  --- When it stops being valid, the same.
  not_after_ns: integer
  --- Whether its chain was verified against roots the side that read
  --- it trusts, and passed: false where that side verifies nothing.
  verified: boolean
  --- The certificate, DER.
  der: string
  --- The SHA-256 of `der`, lower-case hex.
  sha256: string
  --- Its public key pin, as [`ClientOptions.pin`] and
  --- [`cosmic.http`]'s `opts.pin` take one: `sha256//` and the base64
  --- of the SHA-256 of its SubjectPublicKeyInfo.
  pin: string
end

--- What a connection's handshake settled: see [`Net.Conn`]'s `tls`.
local record Info
  --- "TLSv1.3", or "TLSv1.2" where the end was made `classical`.
  version: string
  --- The cipher suite the handshake agreed on, such as
  --- "TLS_AES_256_GCM_SHA384": always a 256-bit cipher, as neither end
  --- offers AES-128.
  cipher?: string
  --- The key exchange group the handshake agreed on, such as
  --- "X25519MLKEM768", post-quantum ML-KEM joined with X25519. It is
  --- one of the hybrid groups unless the end was made `classical`;
  --- nil where it agreed on none.
  group?: string
  --- The protocol ALPN chose; nil where none was.
  alpn?: string
  --- On a server, the name the client asked for (SNI): nil where it
  --- named none, or one with a byte no host name has. On a client, the
  --- name it verified the server against.
  server_name?: string
  --- The peer's certificate: the server's, on a client; nil where the
  --- peer presented none, as a client does to a server that asks for
  --- none.
  peer?: Peer
end

--- What [`Tls.client`] takes. With none of `roots`, `ca` and `pin`, a
--- client trusts what [`cosmic.http`] does with none.
local record ClientOptions
  --- The CA roots to trust, as [`cosmic.http`]'s `opts.roots` names
  --- them: "minimal", "mozilla", "none", or a list of the SHA-256
  --- digests of roots this binary carries; nil for
  --- [`Http.default_roots`]. The certificates `$SSL_CERT_FILE` names
  --- are trusted besides, but with "none".
  roots?: string | {string}
  --- Certificates to trust besides `roots`: PEM, or one DER. A private
  --- CA's root is given here, with `roots = "none"` to trust it alone,
  --- when Mozilla's distrust dates and OneCRL, which come with the
  --- carried roots, are not read either.
  ca?: string
  --- One public key pin or more, as [`Peer.pin`] words one: the
  --- server's key must be one of them, besides its chain verifying.
  --- [`Http.public_key_pin`] makes one from a certificate.
  pin?: string | {string}
  --- False to verify no chain and no name: what the server presents is
  --- taken as it is, but a `pin` is still held to. True by default.
  verify?: boolean
  --- The protocols offered by ALPN, at most 8, each 1 to 255 bytes, in
  --- the order preferred; nil for none.
  alpn?: {string}
  --- A certificate and its key to present to a server that asks for
  --- one (mutual TLS); nil for none.
  identity?: Pair
  --- True to take a server that offers no hybrid ML-KEM key exchange,
  --- over TLS 1.2 too: its key exchange is classical, so a recording of
  --- the session is open to a future quantum computer. False by default,
  --- which fails such a handshake, its error naming this option.
  classical?: boolean
end

--- What [`Peer`] reads of the raw module's certificate.
local function peer_of(raw_peer: raw_tls.Peer): Peer
  return {
    subject = raw_peer.subject, issuer = raw_peer.issuer, serial = raw_peer.serial,
    names = raw_peer.names, addresses = raw_peer.addresses, uris = raw_peer.uris, emails = raw_peer.emails,
    not_before_ns = moment(raw_peer.not_before), not_after_ns = moment(raw_peer.not_after),
    verified = raw_peer.verified, der = raw_peer.der, sha256 = Hash.hex_sha256(raw_peer.der),
    pin = "sha256//" .. Codec.base64(Hash.sha256(raw_peer.public_key)),
  }
end

--- The pins of `pin`, as a set; raises at the caller of [`Tls.client`]
--- on one of the wrong shape.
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

--- What a client connects with: the roots it trusts, parsed once, and
--- what else it holds a server to. A class, made by [`Tls.client`];
--- one serves any number of connections, each its own session of it.
local class Client
  --- Internal: the configuration each session is made of. No caller reads it.
  config: raw_tls.Config
  --- Internal: whether a chain and a name are verified.
  verify: boolean
  --- Internal: the pins a server's key must be among; nil for none.
  pins?: {string: boolean}
  --- Internal: whether every root the binary carries is trusted.
  every: boolean

  --- Internal: a session of this client over the connected socket `fd`,
  --- or over memory where `fd` is false, asking for `server_name`; nil
  --- and why where none can be made.
  --- [`Net.Conn`]'s `start_tls` makes one.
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

  --- Internal: what to do about `trouble`, a failed handshake's words,
  --- where they are that the chain leads to no root this client trusts;
  --- "" where they are not.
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

  --- Internal: true where what a finished handshake settled holds to
  --- the pins; nil and why otherwise.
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

--- What a session's handshake settled, as [`Info`] says it; meaningful
--- only once the handshake is done. [`Net.Conn`]'s `tls` reads it.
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
    error("tls: opts.roots and opts.ca choose what to verify against, so take no verify = false", 2)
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

--- What the first certificate of the PEM chain `pem` says of itself;
--- nil and a [`Failure`] where it cannot be read.
---
---     local leaf = assert(Tls.leaf(pair.cert))
---     print(leaf.names[1], (leaf.not_after_ns - Clock.now_ns()) // Clock.hours(24), "days left")
function Tls.leaf(pem: string): (Leaf) | (nil, Failure)
  local leaf, why = leaf_of(pem)
  if leaf == nil then return nil, Failure.new(why) end
  return leaf
end

--- A source that always returns the pairs `held`: certificates the program
--- holds already, renewed only by a new program.
function Tls.static(held: {Pair}): Source
  return function(_?: integer): ({Pair}) | (nil, Failure)
    if #held == 0 then return nil, Failure.new("tls: static holds no pair") end
    return held
  end
end

--- Certificates obtained from `source` and kept current, for a server's
--- `tls`: nothing is obtained until a server starts, or [`Certs.load`]
--- is called. Raises on options out of range.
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
