--- Generates certificates that the TLS stack can parse, for tests that populate a CA bundle
--- (internal/build/roots_test.tl, internal/build/writer_incremental_test.tl), because [`internal.build.roots`]
--- rejects any root that [`Http.check_certificate`] cannot parse. Test support.

local Codec = require("cosmic.codec")

local record roots_fixture
end

--- Encodes a DER element from `tag`, the length of `body`, and `body`.
local function der(tag: integer, body: string): string
  assert(#body < 128)
  return string.char(tag) .. string.char(#body) .. body
end

--- A P-256 SubjectPublicKeyInfo (nobody holds the private half).
local KEY <const> = assert(Codec.unhex(
  "3059301306072a8648ce3d020106082a8648ce3d0301070342000449cf490741561655d5ae7fa7ca1110739" ..
    "c168f17b8dd1e0c6118c35f31040aba1e351c18ec838368915d47282d5b2e3a04da0d9551dd5c0968c35984" ..
    "53026e8d"))

--- Returns a self-issued CA certificate that the TLS stack can parse, distinguished by `serial` (1 to 127). The
--- signature is a dummy value because parsing a root does not verify its signature.
function roots_fixture.certificate(serial: integer): string
  local ecdsa_sha256 = der(0x30, "\x06\x08\x2a\x86\x48\xce\x3d\x04\x03\x02")
  local name = der(0x30, der(0x31, der(0x30, "\x06\x03\x55\x04\x03" .. der(0x0c, "root"))))
  local validity = der(0x30, der(0x17, "250101000000Z") .. der(0x17, "350101000000Z"))
  local basic_constraints = der(0x30, "\x06\x03\x55\x1d\x13\x01\x01\xff" .. der(0x04, "\x30\x03\x01\x01\xff"))
  -- Both the TBSCertificate and the whole certificate are over 127 bytes and at most 255 bytes, so each length takes
  -- one byte after 0x81.
  local body = der(0xa0, der(0x02, "\2")) .. der(0x02, string.char(serial)) ..
    ecdsa_sha256 .. name .. validity .. name .. KEY .. der(0xa3, der(0x30, basic_constraints))
  assert(#body > 127 and #body < 256)
  local tbs = "\x30\x81" .. string.char(#body) .. body
  local whole = tbs .. ecdsa_sha256 .. der(0x03, "\0" .. der(0x30, der(0x02, "\1") .. der(0x02, "\1")))
  assert(#whole < 256)
  return "\x30\x81" .. string.char(#whole) .. whole
end

return roots_fixture
