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
local Der = require("cosmic.internal.der")
local Failure = require("cosmic.failure")
-- The raw module behind it; see cosmic/store.tl for why it is off the
-- public surface.
local http = require("cosmic.internal.http")

local record X509
  --- The digest a signature is over, or "none" for a key that signs the
  --- message itself (Ed25519).
  enum Digest
    "sha256"
    "sha384"
    "sha512"
    "none"
  end

  --- What [`X509.verify`] takes.
  record VerifyOptions
    --- The certificates, as DER, a chain must end at: one of them is the
    --- trust anchor. At least one.
    anchors: {string}
    --- When the chain must be valid, in nanoseconds since the epoch, as
    --- [`Clock.now_ns`] reads it; now when nil.
    at_ns?: integer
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
--- asked. Nil and a [`Failure`] naming the first certificate (1 the
--- leaf) and what is wrong with it otherwise, a certificate AWS-LC
--- cannot read included. What a certificate is for beyond that (a key
--- usage, a policy) is the caller's to check. Raises on no anchors, an
--- empty chain, a chain of more than 16 certificates or more than 4096
--- anchors, an empty host or one holding a NUL, and when there was no
--- memory to check it.
---
---     local ok, why = X509.verify(chain, { anchors = { root } })
function X509.verify(chain: {string}, opts: X509.VerifyOptions): (true) | (nil, Failure)
  if #opts.anchors == 0 then error("x509: opts.anchors names at least one certificate", 2) end
  if #chain == 0 then error("x509: the chain holds its leaf at least", 2) end
  local at = (opts.at_ns or Clock.now_ns()) // NS
  local ok, why = http.verify_chain(chain, opts.anchors, at, opts.host, opts.code_signing == true)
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
function X509.check_signature(cert: string, digest: X509.Digest, message: string, signature: string): boolean
  return http.verify_signature(cert, digest, message, signature)
end

--- The DER ECDSA-Sig-Value (RFC 3279) of `raw`, R then S as big-endian
--- integers of one size each, the form JWS (RFC 7518) and Mozilla's
--- content signatures carry. Nil and a [`Failure`] for bytes of an odd
--- or zero length.
---
---     local der = assert(X509.ecdsa_der(raw))
function X509.ecdsa_der(raw: string): (string) | (nil, Failure)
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
function X509.pem_chain(text: string): ({string}) | (nil, Failure)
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

return X509
