--- Verifies X.509 certificate chains against anchors the caller names, and checks signatures under a certificate's
--- key. Use this for protocols that sign with certificates outside TLS, such as a WebAuthn attestation or a signed
--- feed. A TLS connection checks its own peer against the trust store. This module does not touch that store.
---
---     local ok, why = X509.verify(chain, { anchors = { root }, host = "signer.example" })
---     assert(ok, why)
---     assert(X509.check_signature(chain[1], "sha384", message, signature))
---
--- - [`X509.verify`] checks a chain through AWS-LC: every signature, validity period, and CA and name constraint as
---   RFC 5280 defines them.
--- - [`X509.check_signature`] checks a signature under a leaf's key.
--- - [`X509.ecdsa_der`] converts a raw ECDSA signature (R then S, as in JWS and content signatures) into the DER that
---   X.509 takes.
--- - [`X509.pem_chain`] reads the certificates of a PEM file as DER.
--- - [`X509.decode`] reads a certificate's version, subject and extensions, for protocols that inspect a certificate.
---
--- A chain is only as good as its anchors. Pass only the root the protocol names (pinned by its hash where the
--- protocol requires it), not a whole bundle, so no other CA can vouch for a signer. An anchor must be a self-issued
--- root. An intermediate passed as an anchor does not end a path.
---
--- This module does not check whether a certificate is revoked (no CRL, OCSP or OneCRL). It checks extended key usage
--- only on the leaf, never on an intermediate. A protocol that needs either check must do it itself.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Failure = require("cosmic.failure")
local type Time = require("cosmic.time")
-- The raw module behind it; see cosmic/store.tl for why it is off the
-- public surface.
local raw_x509 = require("internal.cosmic.x509")

local record X509
  --- The digest a signature is over, or "none" for a key that signs the
  --- message itself (Ed25519).
  enum Digest
    "sha256"
    "sha384"
    "sha512"
    "none"
  end

  --- One attribute of a Name. Its value is a string of any ASN.1 string type, read as is.
  record Attribute
    --- Its object identifier, dotted: "2.5.4.3" for a common name.
    oid: string
    --- Its value's content bytes.
    value: Codec.Bytes
  end

  --- One extension of a certificate.
  record Extension
    --- Its object identifier, dotted.
    oid: string
    --- Whether it is marked critical.
    critical: boolean
    --- The DER its extnValue OCTET STRING holds.
    value: Codec.Bytes
  end

  --- What [`X509.decode`] finds in a certificate.
  record Certificate
    --- Its version as the certificate numbers it: 3 for X.509 v3.
    version: integer
    --- Its subject's attributes, in order.
    subject: {Attribute}
    --- Its extensions, in order.
    extensions: {Extension}
    --- Whether its basicConstraints say it is a CA.
    ca: boolean
    --- Its public key's kind: "p256", "p384" or "p521" for ECDSA on
    --- that curve, "ed25519", "rsa", or "other".
    key: string
  end

  --- What [`X509.verify`] takes.
  record VerifyOptions
    --- Trust anchor certificates as DER. A chain must end at one of them. Must contain at least one.
    anchors: {Codec.Bytes}
    --- When the chain must be valid, in nanoseconds since the epoch, as
    --- [`Clock.now_ns`] reads it; now when nil.
    at_ns?: Time.Instant
    --- A DNS name the leaf's subjectAltName must hold, matched as TLS
    --- matches a host (a wildcard covers one label). The subject's
    --- common name is never matched. Not empty.
    host?: string
    --- Whether the leaf's extended key usage must hold id-kp-codeSigning.
    code_signing?: boolean
  end
end

local NS <const> = 1000000000

--- Returns true when `chain` verifies against one of `opts.anchors` at `opts.at_ns`. `chain` holds DER certificates
--- with the leaf first and any intermediates in any order. Verification checks that every signature is valid, every
--- certificate is within its validity period, and each issuer is a CA whose constraints allow the path. Where asked,
--- it also checks that the leaf matches `opts.host` and allows code signing. A path-length limit in an anchor itself
--- is not applied, because the caller vouches for it.
---
--- Otherwise returns nil and a [`Failure`] naming the first bad certificate (1 is the leaf) and what is wrong with
--- it. This includes a certificate AWS-LC cannot read, and a host with an empty label such as ".example". Any further
--- check on what a certificate is for (such as a key usage or a policy) is up to the caller.
---
--- Raises if `opts.anchors` is empty, `chain` is empty, `chain` has more than 16 certificates, `opts.anchors` has
--- more than 4096 anchors, `opts.host` is empty or contains a NUL, or there is not enough memory.
---
---     local ok, why = X509.verify(chain, { anchors = { root } })
function X509.verify(chain: {Codec.Bytes}, opts: X509.VerifyOptions): (true) | (nil, Failure)
  if #opts.anchors == 0 then error("x509: opts.anchors names at least one certificate", 2) end
  -- mutation: redundant: raw_x509.verify_chain (core/trust.c) raises the same for an empty chain
  if #chain == 0 then error("x509: the chain holds its leaf at least", 2) end
  local host = opts.host
  -- One that starts with a dot would match a leaf of any name under it.
  if host ~= nil and (host:sub(1, 1) == "." or host:find("..", 1, true) ~= nil) then
    return nil, Failure.new("x509: opts.host has an empty label, which no certificate names")
  end
  local at = (opts.at_ns or Clock.now_ns()) // NS
  local ok, why = raw_x509.verify_chain(chain, opts.anchors, at, opts.host, opts.code_signing == true)
  if not ok then return nil, Failure.new("x509: " .. why) end
  return true
end

--- Returns whether `signature` signs `message` under the public key of `cert` (a DER certificate). Supports a DER
--- ECDSA signature (P-256, P-384 or P-521; see [`X509.ecdsa_der`] for a raw one) or an RSA PKCS
--- #1 v1.5 signature, over `message`'s `digest`, or an Ed25519 one with
--- `digest` "none". Returns false if the certificate cannot be read, if the key does not take `digest`, or if the
--- signature does not verify. This checks the key alone. Verify the certificate's chain first. Raises if there is not
--- enough memory.
---
---     assert(X509.check_signature(leaf, "sha256", message, signature))
function X509.check_signature(cert: Codec.Bytes, digest: X509.Digest, message: Codec.Bytes, signature: Codec.Bytes): boolean
  return raw_x509.verify_signature(cert, digest, message, signature)
end

--- Returns the DER ECDSA-Sig-Value (RFC 3279) of `raw`, where `raw` is R then S as equal-size big-endian integers
--- (the form used by JWS, RFC 7518, and Mozilla's content signatures). Returns nil and a [`Failure`] if `raw` has
--- zero or odd length.
---
---     local der = assert(X509.ecdsa_der(raw))
function X509.ecdsa_der(raw: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  if #raw == 0 or #raw % 2 ~= 0 then
    return nil, Failure.new(("x509: a raw ECDSA signature is R and S of equal size; its length in bytes is %d"):format(
      #raw))
  end
  local half = #raw // 2
  return Der.sequence(Der.unsigned(raw:sub(1, half)), Der.unsigned(raw:sub(half + 1)))
end

--- Returns the DER certificates from the PEM `text` in order, reading each CERTIFICATE block and skipping other
--- blocks and surrounding text. Returns nil and a [`Failure`] if `text` has no CERTIFICATE block or a block is not
--- valid base64. Does not parse the certificates; [`X509.verify`] does.
---
---     local chain = assert(X509.pem_chain(assert(Fs.read("chain.pem"))))
function X509.pem_chain(text: string): ({Codec.Bytes}) | (nil, Failure)
  local found: mut {string} = {}
  for body in text:gmatch("%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-(.-)%-%-%-%-%-END CERTIFICATE%-%-%-%-%-") do
    local der, why = Codec.unbase64((body:gsub("%s", "")))
    if der == nil then
      return nil, Failure.new(("x509: certificate %d is not base64: %s"):format(#found + 1, tostring(why)))
    end
    found[#found + 1] = der
  end
  if #found == 0 then return nil, Failure.new("x509: no CERTIFICATE block in the text") end
  return found
end

--- Returns the dotted form of the OBJECT IDENTIFIER in `content`, or nil if `content` is invalid. An identifier with
--- an arc past 2^56 (such as a 2.25 UUID) is formatted as "x" followed by its hex content. No dotted form
--- equals that text, so it never matches an identifier that a caller looks for.
local function dotted(content: string): string?
  if #content == 0 then return nil end
  local valid = ((content:byte(#content) or 0x80) & 0x80) == 0 and content:find("[\0-\127]\128") == nil and
    content:byte(1) ~= 0x80
  if not valid then return nil end
  local arcs: mut {string} = {}
  local arc = 0
  for i = 1, #content do
    local byte = assert(content:byte(i))
    if arc == 0 and byte == 0x80 then return nil end
    if arc > (math.maxinteger >> 7) then return "x" .. Codec.hex(content) end
    arc = (arc << 7) | (byte & 0x7f)
    if (byte & 0x80) == 0 then
      if #arcs == 0 then
        local first = if arc < 40 then 0 elseif arc < 80 then 1 else 2 end
        arcs[#arcs + 1] = tostring(first)
        arcs[#arcs + 1] = tostring(arc - 40 * first)
      else
        arcs[#arcs + 1] = tostring(arc)
      end
      arc = 0
    elseif i == #content then
      return nil
    end
  end
  return table.concat(arcs, ".")
end

--- Returns the attributes of the Name (a SEQUENCE of SETs) in `content`, or nil if `content` is invalid.
local function attributes(content: string): {X509.Attribute}?
  local sets = Der.elements(content)
  if sets == nil then return nil end
  local found: mut {X509.Attribute} = {}
  for _, set in ipairs(sets) do
    local pairs_of = if set.tag == 0x31 then Der.elements(set.content) else nil end
    if pairs_of == nil then return nil end
    for _, pair in ipairs(pairs_of) do
      local parts = if pair.tag == 0x30 then Der.elements(pair.content) else nil end
      local oid = if parts == nil then nil else parts[1] end
      local value = if parts == nil then nil else parts[2] end
      local name = if oid ~= nil and oid.tag == 0x06 then dotted(oid.content) else nil end
      if parts == nil or #parts ~= 2 or name == nil or value == nil then return nil end
      found[#found + 1] = { oid = name, value = value.content }
    end
  end
  return found
end

--- Returns the extensions (a SEQUENCE of Extension) in `content`, or nil if `content` is invalid.
local function extensions_of(content: string): {X509.Extension}?
  local items = Der.elements(content)
  if items == nil then return nil end
  local found: mut {X509.Extension} = {}
  for _, item in ipairs(items) do
    local parts = if item.tag == 0x30 then Der.elements(item.content) else nil end
    if parts == nil or #parts < 2 or #parts > 3 then return nil end
    local oid, last = assert(parts[1]), assert(parts[#parts])
    local flag = if #parts == 3 then parts[2] else nil end
    local name = if oid.tag == 0x06 then dotted(oid.content) else nil end
    if name == nil or last.tag ~= 0x04 or (flag ~= nil and (flag.tag ~= 0x01 or #flag.content ~= 1)) then
      return nil
    end
    found[#found + 1] = { oid = name, critical = flag ~= nil and flag.content ~= "\0", value = last.content }
  end
  return found
end

--- Returns the key kind (as in [`X509.Certificate`]'s `key`) for the SubjectPublicKeyInfo in `content`.
local CURVES <const>: {string: string} = {
  ["1.2.840.10045.3.1.7"] = "p256", ["1.3.132.0.34"] = "p384", ["1.3.132.0.35"] = "p521",
}
local function key_kind(content: string): string
  local parts = Der.elements(content)
  local algorithm = if parts == nil then nil else parts[1] end
  local ids = if algorithm ~= nil and algorithm.tag == 0x30 then Der.elements(algorithm.content) else nil end
  local oid = if ids == nil then nil else ids[1] end
  local param = if ids == nil then nil else ids[2] end
  local name = if oid ~= nil and oid.tag == 0x06 then dotted(oid.content) else nil end
  if name == "1.3.101.112" then return "ed25519" end
  if name == "1.2.840.113549.1.1.1" then return "rsa" end
  if name == "1.2.840.10045.2.1" and param ~= nil and param.tag == 0x06 then
    return CURVES[dotted(param.content) or ""] or "other"
  end
  return "other"
end

--- Whether the basicConstraints value `value` says cA.
local function says_ca(value: string): boolean
  local parts = Der.sequence_of(value)
  local first = if parts == nil then nil else parts[1] end
  return first ~= nil and first.tag == 0x01 and first.content ~= "\0"
end

--- Returns what the DER certificate `der` says as an [`X509.Certificate`]: its version, subject attributes and
--- extensions. Returns nil and a [`Failure`] if AWS-LC cannot read `der` as a certificate or its parts are not where
--- RFC 5280 puts them. Does not check any signature; [`X509.verify`] does.
---
---     local cert = assert(X509.decode(chain[1]))
---     assert(cert.version == 3 and not cert.ca)
function X509.decode(der: Codec.Bytes): (X509.Certificate) | (nil, Failure)
  local readable, unread = raw_x509.check_certificate(der)
  if not readable then return nil, Failure.new("x509: " .. unread) end
  local outer = Der.sequence_of(der)
  local tbs = if outer == nil then nil else outer[1] end
  local fields = if tbs ~= nil and tbs.tag == 0x30 then Der.elements(tbs.content) else nil end
  if fields == nil then return nil, Failure.new("x509: no TBSCertificate") end
  -- version [0] is absent for v1, so every later field moves by one.
  local version = 1
  local at = 1
  local first = fields[1]
  if first ~= nil and first.tag == 0xa0 then
    local number = Der.read(first.content, 1)
    -- mutation: redundant: raw_x509.check_certificate (AWS-LC) refuses such a version first
    if number == nil or number.tag ~= 0x02 or #number.content ~= 1 then
      return nil, Failure.new("x509: the version is not an INTEGER")
    end
    version = assert(number.content:byte(1)) + 1
    at = 2
  end
  -- serialNumber, signature, issuer, validity, subject.
  local subject = fields[at + 4]
  local names = if subject ~= nil and subject.tag == 0x30 then attributes(subject.content) else nil end
  if names == nil then return nil, Failure.new("x509: the subject is not a Name") end
  local spki = fields[at + 5]
  -- mutation: redundant: raw_x509.check_certificate (AWS-LC) refuses a certificate with no SubjectPublicKeyInfo first
  if spki == nil or spki.tag ~= 0x30 then
    return nil, Failure.new("x509: no SubjectPublicKeyInfo")
  end
  local extensions: {X509.Extension} = {}
  local seen_extensions = false
  for i = at + 6, #fields do
    local field = assert(fields[i])
    if field.tag == 0xa3 then
      if seen_extensions then return nil, Failure.new("x509: the extensions are given twice") end
      seen_extensions = true
      local inner = Der.read(field.content, 1)
      local found = if inner ~= nil and inner.tag == 0x30 then extensions_of(inner.content) else nil end
      if found == nil then
        return nil, Failure.new("x509: the extensions are not a list of Extension")
      end
      extensions = found
    end
  end
  local ca = false
  local oids: mut {string: boolean} = {}
  for _, extension in ipairs(extensions) do
    -- RFC 5280 section 4.2: one instance of an extension at most.
    if oids[extension.oid] == true then
      return nil, Failure.new("x509: the extension " .. extension.oid .. " is given twice")
    end
    oids[extension.oid] = true
    if extension.oid == "2.5.29.19" then ca = says_ca(extension.value) end
  end
  return { version = version, subject = names, extensions = extensions, ca = ca, key = key_kind(spki.content) }
end

return X509
