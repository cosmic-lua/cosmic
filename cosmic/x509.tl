--- X.509 certificate chains checked against anchors the caller names,
--- and signatures checked under a certificate's key: what a protocol
--- that signs with certificates outside TLS needs, such as a WebAuthn
--- attestation or a signed feed. A TLS connection checks its own peer
--- against the trust store; this module does not touch that store.
---
---     local ok, why = X509.verify(chain, { anchors = { root }, host = "signer.example" })
---     assert(ok, why)
---     assert(X509.check_signature(chain[1], "sha384", message, signature))
---
--- - [`X509.verify`] checks a chain: every signature, validity period
---   and CA and name constraint, as RFC 5280 has them, through AWS-LC.
--- - [`X509.check_signature`] checks a signature under a leaf's key.
--- - [`X509.ecdsa_der`] turns a raw ECDSA signature (R then S, as JWS
---   and content signatures carry one) into the DER that X.509 takes.
--- - [`X509.pem_chain`] reads the certificates of a PEM file as DER.
--- - [`X509.decode`] reads a certificate's version, subject and
---   extensions, for a protocol that asks what one says.
---
--- A chain is only as good as its anchors: pass the one root the
--- protocol names (pinned by its hash where it says so), not a whole
--- bundle, so that no other CA can vouch for a signer. An anchor is a
--- self-issued root: an intermediate passed as one ends no path.
---
--- Nothing here asks whether a certificate is revoked (no CRL, OCSP or
--- OneCRL), and only the leaf's extended key usage is checked, never an
--- intermediate's: a protocol that needs either checks it itself.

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

  --- One attribute of a Name, its value a string of any ASN.1 string
  --- type, read as is.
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
    --- The certificates, as DER, a chain must end at: one of them is the
    --- trust anchor. At least one.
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

--- True when `chain`, certificates as DER with the leaf first and then
--- any intermediates in any order, chains to one of `opts.anchors` at
--- `opts.at_ns`: every signature verifies, every certificate is within
--- its validity period, each issuer is a CA whose constraints allow the
--- path, and the leaf holds `opts.host` and is for code signing where
--- asked. A path-length limit in an anchor itself is not applied: the
--- caller vouches for it. Nil and a [`Failure`] naming the first
--- certificate (1 the leaf) and what is wrong with it otherwise, a certificate AWS-LC
--- cannot read included, and for a host with an empty label, such as
--- ".example". What a certificate is for beyond that (a key
--- usage, a policy) is the caller's to check. Raises on no anchors, an
--- empty chain, a chain of more than 16 certificates or more than 4096
--- anchors, an empty host or one holding a NUL, and when there was no
--- memory to check it.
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

--- Whether `signature` is one of `message` under the public key of
--- `cert`, one certificate as DER: an ECDSA signature as DER (P-256,
--- P-384 or P-521; see [`X509.ecdsa_der`] for a raw one) or an RSA PKCS
--- #1 v1.5 signature, over `message`'s `digest`, or an Ed25519 one with
--- `digest` "none". False for a certificate that cannot be read, a key
--- that does not take `digest`, and a signature that does not verify.
--- It checks the key alone: verify the certificate's chain first.
--- Raises when there was no memory to check it.
---
---     assert(X509.check_signature(leaf, "sha256", message, signature))
function X509.check_signature(cert: Codec.Bytes, digest: X509.Digest, message: Codec.Bytes, signature: Codec.Bytes): boolean
  return raw_x509.verify_signature(cert, digest, message, signature)
end

--- The DER ECDSA-Sig-Value (RFC 3279) of `raw`, R then S as big-endian
--- integers of one size each, the form JWS (RFC 7518) and Mozilla's
--- content signatures carry. Nil and a [`Failure`] for bytes of an odd
--- or zero length.
---
---     local der = assert(X509.ecdsa_der(raw))
function X509.ecdsa_der(raw: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  if #raw == 0 or #raw % 2 ~= 0 then
    return nil, Failure.new(("x509: a raw ECDSA signature is R and S of one size each; its length in bytes is %d"):format(
      #raw))
  end
  local half = #raw // 2
  return Der.sequence(Der.unsigned(raw:sub(1, half)), Der.unsigned(raw:sub(half + 1)))
end

--- The certificates of the PEM `text`, as DER, in the order they come:
--- each CERTIFICATE block, other blocks and text around them skipped.
--- Nil and a [`Failure`] for text with no such block, or a block that is
--- not base64. It reads no certificate: [`X509.verify`] does.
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

--- The dotted form of the OBJECT IDENTIFIER whose content is `content`,
--- or nil where it is not one. An identifier with an arc past 2^56
--- (a 2.25 UUID, say) is spelled "x" and its content's hex instead,
--- which no dotted form equals: such a one is never one asked about.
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

--- The attributes of the Name whose content (a SEQUENCE of SETs) is
--- `content`, or nil where it is not one.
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

--- The extensions whose content (a SEQUENCE of Extension) is `content`,
--- or nil where it is not one.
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

--- The kind of key, as [`X509.Certificate`]'s `key` names it, of the
--- SubjectPublicKeyInfo whose content is `content`.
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

--- What the certificate `der` says: its version, its subject's
--- attributes and its extensions, as [`X509.Certificate`] names them.
--- Nil and a [`Failure`] where AWS-LC cannot read it as one certificate
--- or its parts are not where RFC 5280 puts them. It checks no
--- signature: [`X509.verify`] does.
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
