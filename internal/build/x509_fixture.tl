--- Certificate chains signed for real, with P-256 keys drawn for each
--- run, for the tests of [`cosmic.x509`] and of the modules that check a
--- chain with it. Test support.

local Der = require("internal.cosmic.der")
local Key = require("cosmic.key")

local record x509_fixture
  --- A certificate and the key it names.
  record Issued
    --- The certificate, as DER.
    der: string
    --- The secret key of its public key.
    key: Key.Secret
  end

  --- A root CA, an intermediate CA under it, and a leaf under that.
  record Chain
    root: Issued
    middle: Issued
    leaf: Issued
  end

  --- What [`x509_fixture.issue`] takes.
  record Options
    --- The subject's common name.
    name: string
    --- The serial number, 1 or more.
    serial: integer
    --- The issuer; the certificate signs itself when nil.
    issuer?: Issued
    --- Whether it is a CA: basicConstraints cA, critical.
    ca?: boolean
    --- DNS names for its subjectAltName.
    dns?: {string}
    --- Whether its extended key usage is id-kp-codeSigning alone.
    code_signing?: boolean
    --- Its validity period as UTCTime, "250101000000Z" and
    --- "350101000000Z" when nil.
    not_before?: string
    not_after?: string
    --- Its key; drawn when nil.
    key?: Key.Secret
    --- Its subject as DER, in place of a Name of `name` alone.
    subject?: string
    --- More extensions, each an Extension's DER.
    extensions?: {string}
    --- The SubjectPublicKeyInfo DER it names in place of `key`'s, for a
    --- certificate that carries a key whose secret nobody here holds.
    spki?: string
  end
end

local ECDSA_SHA256 <const> = Der.sequence(Der.oid("1.2.840.10045.4.3.2"))

--- Returns the Name for `attributes`, each a dotted object identifier and a UTF8String value, one per set, in order.
function x509_fixture.name(attributes: {{string}}): string
  local sets: mut {string} = {}
  for _, pair in ipairs(attributes) do
    sets[#sets + 1] = Der.element(0x31, Der.sequence(Der.oid(assert(pair[1])), Der.element(0x0c, assert(pair[2]))))
  end
  return Der.sequence(table.unpack(sets))
end

--- Returns the Name for one common name.
local function name_of(common: string): string
  return x509_fixture.name({ { "2.5.4.3", common } })
end

--- Returns the Extension for `oid` with DER `value`, marked critical if `critical` is true.
function x509_fixture.extension(oid: string, critical: boolean, value: string): string
  local flag = if critical then Der.element(0x01, "\xff") else "" end
  return Der.sequence(Der.oid(oid), flag, Der.element(0x04, value))
end
local extension = x509_fixture.extension

--- Returns `key`'s ECDSA signature of `message`, as DER.
function x509_fixture.signature(key: Key.Secret, message: string): string
  local raw = key:sign(message)
  return Der.sequence(Der.unsigned(raw:sub(1, 32)), Der.unsigned(raw:sub(33, 64)))
end

--- Returns a certificate described by `opts`, signed by its issuer's key.
function x509_fixture.issue(opts: x509_fixture.Options): x509_fixture.Issued
  local key = opts.key or Key.generate("p256")
  local issuer = opts.issuer
  local subject = opts.subject or name_of(opts.name)
  local issuer_name = subject
  local signer = key
  if issuer ~= nil then
    local parts = assert(Der.sequence_of(issuer.der))
    local tbs = assert(Der.elements(assert(parts[1]).content))
    -- The issuer's subject: after version, serial, algorithm, issuer and
    -- validity.
    local named = assert(tbs[6])
    issuer_name = Der.element(named.tag, named.content)
    signer = issuer.key
  end
  local extensions: mut {string} = {}
  if opts.ca == true then
    extensions[#extensions + 1] = extension("2.5.29.19", true, Der.sequence(Der.element(0x01, "\xff")))
  end
  if opts.dns ~= nil then
    local names: mut {string} = {}
    for _, dns in ipairs(opts.dns) do
      names[#names + 1] = Der.element(0x82, dns)
    end
    extensions[#extensions + 1] = extension("2.5.29.17", false, Der.sequence(table.unpack(names)))
  end
  if opts.code_signing == true then
    extensions[#extensions + 1] = extension("2.5.29.37", false, Der.sequence(Der.oid("1.3.6.1.5.5.7.3.3")))
  end
  for _, more in ipairs(opts.extensions or {}) do
    extensions[#extensions + 1] = more
  end
  local validity = Der.sequence(Der.element(0x17, opts.not_before or "250101000000Z"),
    Der.element(0x17, opts.not_after or "350101000000Z"))
  local tbs = Der.sequence(Der.element(0xa0, Der.unsigned("\2")), Der.unsigned(string.pack(">I4", opts.serial)),
    ECDSA_SHA256, issuer_name, validity, subject, opts.spki or key.public:spki(),
    Der.element(0xa3, Der.sequence(table.unpack(extensions))))
  local der = Der.sequence(tbs, ECDSA_SHA256, Der.bits(x509_fixture.signature(signer, tbs)))
  return { der = der, key = key }
end

--- Returns a root CA, an intermediate CA under it, and a leaf under that naming `dns` (defaults to ["leaf.example"]).
function x509_fixture.chain(dns?: {string}, code_signing?: boolean): x509_fixture.Chain
  local root = x509_fixture.issue({ name = "root", serial = 1, ca = true })
  local middle = x509_fixture.issue({ name = "middle", serial = 2, ca = true, issuer = root })
  local leaf = x509_fixture.issue({ name = "leaf", serial = 3, issuer = middle, dns = dns or { "leaf.example" },
    code_signing = code_signing })
  return { root = root, middle = middle, leaf = leaf }
end

return x509_fixture
