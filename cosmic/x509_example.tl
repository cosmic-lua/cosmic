--- Worked examples for [`cosmic.x509`]. `cosmic docs` shows each one under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local X509 = require("cosmic.x509")

--- A timestamp when these certificates are valid, so the examples pass in any year. A real program omits `at_ns` to
--- check against the current time; with a fixed timestamp, no certificate expires.
local AT_NS <const> = Clock.seconds(1893456000)

--- A P-256 root certificate.
local ROOT <const> = [[
-----BEGIN CERTIFICATE-----
MIIBPzCB5aADAgECAgEBMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHJvb3QwHhcN
MjYxMjIzMDUxODIyWhcNNDYxMjIzMDUxODIyWjAPMQ0wCwYDVQQDDARyb290MFkw
EwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEbpKFxy+xxtoaV/MGASXvZbKNFb4YoWqp
KE6XFSramvDMxWQ5pfue8JfT8YwSRCrrMmxXHwiyxCWWT+Rwne0o1KMyMDAwDwYD
VR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUhqo1aT4HCVJAYsEQ9YhnHIc4MOIwCgYI
KoZIzj0EAwIDSQAwRgIhAI6IQTz4CfKlMJQZWC0Pybim4FNghzDW9GBxGd6YATSx
AiEAsPOLS/MYgXwEaXwPuXMeP7/MQjElSAWY+irlA9zka/0=
-----END CERTIFICATE-----
]]

--- The certificate it issued for signer.example, which may sign code.
local LEAF <const> = [[
-----BEGIN CERTIFICATE-----
MIIBgTCCASegAwIBAgIBAjAKBggqhkjOPQQDAjAPMQ0wCwYDVQQDDARyb290MB4X
DTI2MTIyMzA1MTgyMloXDTQ2MTIyMzA1MTgyMlowETEPMA0GA1UEAwwGc2lnbmVy
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEyfIMgjeEytNvak6mtTrKgzBzqRZQ
4KAw73jTbitI3/DJK3D2vUzQDPsgRk+V9vri7p61RxzSla+81sS3qU/GRaNyMHAw
GQYDVR0RBBIwEIIOc2lnbmVyLmV4YW1wbGUwEwYDVR0lBAwwCgYIKwYBBQUHAwMw
HQYDVR0OBBYEFDwSVyzrj9veIsGfPZ6o3WdQMhXpMB8GA1UdIwQYMBaAFIaqNWk+
BwlSQGLBEPWIZxyHODDiMAoGCCqGSM49BAMCA0gAMEUCIQCrtgdLsRxuDMvBaLH6
hZOM99mfbByF1cyhyWXY5SNRWQIgNG8CCPGhnZOF9Ux746WUsooFRDO6M8Kmfo3w
A22VNfw=
-----END CERTIFICATE-----
]]

local record Example
end

--- Checks a signed message: first verify the chain up to the one root the protocol names for the expected host, then
--- verify the signature under the leaf's key. Convert a raw signature (R then S, as in JWS) to DER first.
function Example.verify()
  local chain = assert(X509.pem_chain(LEAF))
  local root = assert(assert(X509.pem_chain(ROOT))[1])
  -- `at_ns` is for these certificates alone: leave it out, and the chain must be valid now.
  assert(X509.verify(chain, { anchors = { root }, host = "signer.example", code_signing = true, at_ns = AT_NS }))
  local message = "release 1.2.0"
  local signature = assert(X509.ecdsa_der(assert(Codec.unhex(
    "942f5ade8ba71143fabb884b3de32518cf5aa1327d1aaa8feaa69a6dddfa77a8" ..
      "ccbcc5eef910cf7e0d56ab92111fdf9fca315bbca32ca54310cf6cfa5100cad4"))))
  local leaf = assert(chain[1])
  assert(X509.check_signature(leaf, "sha256", message, signature))
  assert(not X509.check_signature(leaf, "sha256", message .. " ", signature))
  -- A chain that is good for another host is refused.
  local ok, why = X509.verify(chain, { anchors = { root }, host = "other.example", at_ns = AT_NS })
  print(ok, why)
  assert(ok == nil and tostring(why):find("^x509: certificate 1: ") ~= nil, tostring(why))
end

--- What a certificate says of itself. Reading it checks nothing: verify its
--- chain before believing it.
function Example.decode()
  local leaf = assert(X509.decode(assert(assert(X509.pem_chain(LEAF))[1])))
  local name = assert(leaf.subject[1])
  print(leaf.version, leaf.key, leaf.ca, name.value) -- 3  p256  false  signer
  assert(leaf.version == 3 and leaf.key == "p256" and not leaf.ca)
  -- 2.5.4.3 is a common name, and 2.5.29.17 the subject's alternative names.
  assert(name.oid == "2.5.4.3" and name.value == "signer")
  local alternative = false
  for _, extension in ipairs(leaf.extensions) do
    if extension.oid == "2.5.29.17" then alternative = true end
  end
  assert(alternative)
end

return Example
