--- The certificate by which a sandbox's relay ends a program's TLS to the
--- hosts of its `credential` grants ([`internal.cosmic.relay_credential`]).
--- Each start makes its own: a certificate for those hosts alone, signed by
--- an authority whose key is dropped as soon as it has signed that one. The
--- sandbox's program trusts the authority, by a file the start names in its
--- environment ([`Certificate.VARIABLES`]), and nothing else does. The
--- certificate's key is the relay's, and never the program's.
---
--- A machine ([`internal.cosmic.machine_keys`]) keeps its authority in its memory while it runs, to sign for each host that
--- gets a key.

local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local type Tls = require("cosmic.tls")
-- Not cosmic.key: each start of a child would load it, and JSON with it.
local raw_sign = require("internal.cosmic.sign")

local record Certificate
  --- What one sandbox has.
  record Made
    --- The authority's certificate, as PEM, for the program to trust.
    authority: string
    --- The hosts' certificate and its key, for the relay.
    pair: Tls.Pair
  end

  --- What signs certificates that programs trust.
  record Authority
    --- Its certificate, as PEM, for the programs to trust.
    pem: string
    --- A new certificate for the DNS names `hosts`, at least one.
    sign: function(hosts: {string}): (Tls.Pair) | (nil, Failure)
  end

  --- The variables that name a file of trusted certificates, as programs
  --- read them: OpenSSL, Go and Python; curl; git; Node.js; Python's
  --- requests, which pip uses.
  VARIABLES: {string}
end

Certificate.VARIABLES = { "SSL_CERT_FILE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO", "NODE_EXTRA_CA_CERTS",
  "REQUESTS_CA_BUNDLE" }

local P256 <const> = Der.oid("1.2.840.10045.3.1.7")
local ECDSA_SHA256 <const> = Der.sequence(Der.oid("1.2.840.10045.4.3.2"))
local TRUE <const> = Der.element(0x01, "\xff")

--- The whole of UTCTime's range that matters: the key lasts as long as its
--- sandbox, so the dates hold nothing, and a wrong clock breaks nothing.
local VALIDITY <const> = Der.sequence(Der.element(0x17, "200101000000Z"), Der.element(0x17, "491231235959Z"))

--- The Extension `oid` of `value`'s DER.
local function extension(oid: string, critical: boolean, value: string): string
  return Der.sequence(Der.oid(oid), if critical then TRUE else "" end, Der.element(0x04, value))
end

--- The Name of one common name.
local function name_of(common: string): string
  return Der.sequence(Der.element(0x31, Der.sequence(Der.oid("2.5.4.3"), Der.element(0x0c, common))))
end

--- The certificate, as PEM, of the P-256 point `public` for `subject`, signed by the secret `signer` as `issuer`.
local function signed(serial: string, subject: string, public: string, issuer: string, signer: string,
                      extensions: {string}): string
  local body = Der.sequence(Der.element(0xa0, Der.unsigned("\2")), Der.unsigned(serial), ECDSA_SHA256, issuer, VALIDITY,
    subject, Der.sequence(Der.sequence(Der.oid("1.2.840.10045.2.1"), P256), Der.bits(public)), Der.element(0xa3, Der.sequence(table.unpack(extensions))))
  local raw = raw_sign.p256(signer, body)
  local signature = Der.sequence(Der.unsigned(raw:sub(1, 32)), Der.unsigned(raw:sub(33, 64)))
  return Der.pem("CERTIFICATE", Der.sequence(body, ECDSA_SHA256, Der.bits(signature)))
end

--- A new authority. Whoever holds it can sign for any host, to a program that trusts it.
function Certificate.authority(): (Certificate.Authority) | (nil, Failure)
  -- Serial numbers and the authority's name differ in each sandbox: a program that keeps certificates tells two apart.
  local random, why = sys.entropy(32)
  if random == nil then return nil, Failure.new("the relay's certificate: " .. why) end
  local id = random:sub(17, 32)
  local above = raw_sign.p256_secret()
  local authority = name_of("cosmic sandbox " .. Codec.hex(id))
  local pem = signed("\1" .. random:sub(1, 15), authority, raw_sign.p256_public(above), authority, above, {
    extension("2.5.29.19", true, Der.sequence(TRUE, Der.unsigned("\0"))),
    -- keyCertSign alone.
    extension("2.5.29.15", true, Der.element(0x03, "\2\4")),
    extension("2.5.29.14", false, Der.element(0x04, id)),
  })
  return { pem = pem, sign = function(hosts: {string}): (Tls.Pair) | (nil, Failure)
    local serial, unmade = sys.entropy(15)
    if serial == nil then return nil, Failure.new("the relay's certificate: " .. unmade) end
    local own = raw_sign.p256_secret()
    local point = raw_sign.p256_public(own)
    local names: mut {string} = {}
    for _, host in ipairs(hosts) do
      names[#names + 1] = Der.element(0x82, host)
    end
    local cert = signed("\1" .. serial, name_of("cosmic sandbox relay"), point, authority, above, {
      extension("2.5.29.17", false, Der.sequence(table.unpack(names))),
      -- digitalSignature alone, and serverAuth.
      extension("2.5.29.15", true, Der.element(0x03, "\7\128")),
      extension("2.5.29.37", false, Der.sequence(Der.oid("1.3.6.1.5.5.7.3.1"))),
      extension("2.5.29.35", false, Der.sequence(Der.element(0x80, id))),
    })
    -- RFC 5915's ECPrivateKey.
    local key = Der.pem("EC PRIVATE KEY", Der.sequence(Der.unsigned("\1"), Der.element(0x04, own), Der.element(0xa0, P256),
      Der.element(0xa1, Der.bits(point))))
    return { cert = cert, key = key }
  end }
end

--- A new certificate for the DNS names `hosts`, at least one, by an authority that signs no other.
---
---     local made = assert(Certificate.make({ "api.github.com" }))
function Certificate.make(hosts: {string}): (Certificate.Made) | (nil, Failure)
  local authority, why = Certificate.authority()
  if authority == nil then return nil, why end
  local pair, unsigned = authority.sign(hosts)
  if pair == nil then return nil, unsigned end
  return { authority = authority.pem, pair = pair }
end

return Certificate
