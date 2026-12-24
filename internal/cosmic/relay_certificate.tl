--- The certificate by which a sandbox's relay ends a program's TLS to the
--- hosts of its `credential` grants ([`internal.cosmic.relay_credential`]).
--- Each start makes its own: a certificate for those hosts alone, signed by
--- an authority whose key is dropped as soon as it has signed that one. The
--- sandbox's program trusts the authority, by a file the start names in its
--- environment ([`Certificate.VARIABLES`]), and nothing else does. The
--- certificate's key is the relay's, and never the program's.

local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")
local sys = require("cosmic.sys")
local type Tls = require("cosmic.tls")

local record Certificate
  --- What one sandbox has.
  record Made
    --- The authority's certificate, as PEM, for the program to trust.
    authority: string
    --- The hosts' certificate and its key, for the relay.
    pair: Tls.Pair
  end

  --- The variables that name a file of trusted certificates, as programs
  --- read them: OpenSSL, Go and Python; curl; git; Node.js; Python's
  --- requests, which pip uses.
  VARIABLES: {string}
end

Certificate.VARIABLES = { "SSL_CERT_FILE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO", "NODE_EXTRA_CA_CERTS",
  "REQUESTS_CA_BUNDLE" }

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

--- The certificate, as PEM, of `key` for `subject`, signed by `signer` as `issuer`.
local function signed(serial: string, subject: string, key: Key.Secret, issuer: string, signer: Key.Secret,
                      extensions: {string}): string
  local body = Der.sequence(Der.element(0xa0, Der.unsigned("\2")), Der.unsigned(serial), ECDSA_SHA256, issuer, VALIDITY,
    subject, key.public:spki(), Der.element(0xa3, Der.sequence(table.unpack(extensions))))
  local raw = signer:sign(body)
  local signature = Der.sequence(Der.unsigned(raw:sub(1, 32)), Der.unsigned(raw:sub(33, 64)))
  return Der.pem("CERTIFICATE", Der.sequence(body, ECDSA_SHA256, Der.bits(signature)))
end

--- A new certificate for the DNS names `hosts`, at least one.
---
---     local made = assert(Certificate.make({ "api.github.com" }))
function Certificate.make(hosts: {string}): (Certificate.Made) | (nil, Failure)
  -- Serial numbers and the authority's name differ in each sandbox: a program that keeps certificates tells two apart.
  local random, why = sys.entropy(48)
  if random == nil then return nil, Failure.new("the relay's certificate: " .. why) end
  local id = random:sub(33, 48)
  local above, own = Key.generate("p256"), Key.generate("p256")
  local authority = name_of("cosmic sandbox " .. Codec.hex(id))
  local names: mut {string} = {}
  for _, host in ipairs(hosts) do
    names[#names + 1] = Der.element(0x82, host)
  end
  local authority_pem = signed("\1" .. random:sub(1, 15), authority, above, authority, above, {
    extension("2.5.29.19", true, Der.sequence(TRUE, Der.unsigned("\0"))),
    -- keyCertSign alone.
    extension("2.5.29.15", true, Der.element(0x03, "\2\4")),
    extension("2.5.29.14", false, Der.element(0x04, id)),
  })
  local pem = signed("\1" .. random:sub(17, 31), name_of("cosmic sandbox relay"), own, authority, above, {
    extension("2.5.29.17", false, Der.sequence(table.unpack(names))),
    -- digitalSignature alone, and serverAuth.
    extension("2.5.29.15", true, Der.element(0x03, "\7\128")),
    extension("2.5.29.37", false, Der.sequence(Der.oid("1.3.6.1.5.5.7.3.1"))),
    extension("2.5.29.35", false, Der.sequence(Der.element(0x80, id))),
  })
  return { authority = authority_pem, pair = { cert = pem, key = own:pem() } }
end

return Certificate
