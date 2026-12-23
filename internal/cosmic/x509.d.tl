-- X.509 certificates at the Lua boundary, as the core (core/trust.c,
-- over AWS-LC) provides them: the CA roots the binary carries, the
-- reading of one certificate, and the checking of a chain or a signature.
-- A fallible function returns `value, ""` on success and `nil, err` on
-- failure.
--- @kind binding

local record x509
  -- The trust store's certificates, as DER.
  record Roots
    -- The binary's own roots, each as the TLS stack reads it.
    carried: {string}
    -- Those $SSL_CERT_FILE added.
    extra: {string}
  end

  -- The trust store's certificates, read the first time they are wanted
  -- and kept, and "", or `nil, err` when they cannot be read.
  roots: function(): Roots?, string

  -- The DER of the SubjectPublicKeyInfo of `cert`, one certificate as
  -- PEM or DER, and "", or `nil, err` when the TLS stack cannot read it
  -- as exactly one. Raises when there was no memory to read it.
  public_key: function(cert: string): string?, string

  -- True and "" when the TLS stack reads `der` as one X.509
  -- certificate, as it reads each CA root the binary carries; false
  -- and its reason when it does not. Raises when there was no memory
  -- to read it.
  check_certificate: function(der: string): boolean, string

  -- True and "" when `chain` (DER, the leaf first) chains to one of
  -- `anchors` (DER) at `at`, seconds since the epoch, and, when given,
  -- the leaf names DNS name `host` and is for code signing; false and
  -- why otherwise. Raises on a list of the wrong shape or length, and
  -- when there was no memory.
  verify_chain: function(chain: {string}, anchors: {string}, at: integer, host?: string,
    code_signing?: boolean): boolean, string

  -- Whether `signature` is one of `message` under the key of `cert`
  -- (DER): DER ECDSA or RSA PKCS #1 v1.5 over `digest`, or Ed25519 with
  -- `digest` "none". Raises on another digest.
  verify_signature: function(cert: string, digest: string, message: string, signature: string): boolean
end

return x509
