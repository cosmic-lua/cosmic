-- Signatures at the Lua boundary, as the core provides them through
-- AWS-LC: Ed25519 (RFC 8032), ECDSA over P-256 (FIPS 186-5), RSA
-- (RFC 8017) and ML-DSA (FIPS 204).
--- @kind binding

local record sign
  -- A secret read once, to sign with many times. Opaque,
  -- so that a signature is always under the public key of its own secret;
  -- wiped when it is collected. A function of the other algorithm raises
  -- on it.
  record SigningKey
    userdata
  end

  -- The signing key of a 32-byte seed. Raises on a seed of another
  -- length.
  ed25519_key: function(seed: string): SigningKey
  -- The 32-byte public key of an Ed25519 signing key.
  ed25519_public: function(key: SigningKey): string
  -- The 64-byte signature of message under an Ed25519 signing key.
  ed25519: function(key: SigningKey, message: string): string
  -- Whether signature is one of message under the public key; false for
  -- a key that is not 32 bytes, one of small order, or a signature that
  -- is not 64.
  ed25519_verify: function(public: string, message: string, signature: string): boolean
  -- A new 32-byte P-256 secret scalar, drawn from the system's entropy.
  -- AWS-LC ends the process when the entropy source fails.
  p256_secret: function(): string
  -- The signing key of a 32-byte secret. Raises on a secret of another
  -- length or out of range.
  p256_key: function(secret: string): SigningKey
  -- The 65-byte uncompressed public point (0x04, X, Y) of a P-256
  -- signing key.
  p256_public: function(key: SigningKey): string
  -- The 64-byte signature (R, S) of message's SHA-256 under a P-256
  -- signing key, by ECDSA with a nonce that mixes the secret, the digest and
  -- fresh random bytes: two signatures of one message differ. AWS-LC
  -- ends the process when the entropy source fails.
  p256: function(key: SigningKey, message: string): string
  -- Whether signature is one of message under the 65-byte public point;
  -- false for any argument of the wrong size or shape.
  p256_verify: function(public: string, message: string, signature: string): boolean
  -- A new RSA key of `bits` (2048, 3072 or 4096; 2048 when nil) and
  -- e = 65537, as a DER RSAPrivateKey. Raises on other bits. AWS-LC ends
  -- the process when the entropy source fails.
  rsa_secret: function(bits?: integer): string
  -- The signing key of a DER RSAPrivateKey. Raises on bytes that are
  -- none or not a consistent key (a public exponent of more than 33 bits
  -- included), and on a key of fewer than 2048 bits or more than 4096 or
  -- whose modulus is not whole bytes.
  rsa_key: function(secret: string): SigningKey
  -- The DER RSAPublicKey of an RSA signing key.
  rsa_public: function(key: SigningKey): string
  -- The PKCS #1 v1.5 signature of message's SHA-256 under an RSA signing
  -- key, as long as the modulus. AWS-LC ends the process when the
  -- entropy source it blinds with fails.
  rsa: function(key: SigningKey, message: string): string
  -- Whether signature is one of message under the DER RSAPublicKey;
  -- false for any argument of the wrong size or shape, for a key of
  -- fewer than 2048 bits or more than 4096, and for one whose public
  -- exponent is more than 33 bits.
  rsa_verify: function(public: string, message: string, signature: string): boolean
  -- The RSASSA-PSS signature of message under an RSA signing key: SHA-256,
  -- MGF1 over SHA-256 and a 32-byte salt drawn anew (JWS PS256), as long
  -- as the modulus. AWS-LC ends the process as for rsa.
  rsa_pss: function(key: SigningKey, message: string): string
  -- Whether signature is the RSASSA-PSS signature rsa_pss makes of message
  -- under the DER RSAPublicKey, its salt 32 bytes; false as rsa_verify is.
  rsa_pss_verify: function(public: string, message: string, signature: string): boolean
  -- The signing key a 32-byte ML-DSA seed expands to at level (44, 65 or
  -- 87). Raises on another level or a seed of another length.
  mldsa_key: function(level: integer, seed: string): SigningKey
  -- The raw public key (1312, 1952 or 2592 bytes) of an ML-DSA signing
  -- key.
  mldsa_public: function(key: SigningKey): string
  -- The expanded private key (2560, 4032 or 4896 bytes) of an ML-DSA
  -- signing key.
  mldsa_expanded: function(key: SigningKey): string
  -- The ML-DSA signature (2420, 3309 or 4627 bytes) of message under an
  -- ML-DSA signing key, in the pure mode with context (empty when nil, at
  -- most 255 bytes) and hedged by fresh random bytes. Raises on a longer
  -- context.
  mldsa: function(key: SigningKey, message: string, context?: string): string
  -- Whether signature is one of message under the raw public key at
  -- level with context (empty when nil); false for any key or signature
  -- of the wrong size or shape. Raises on another level or a context of
  -- more than 255 bytes.
  mldsa_verify: function(level: integer, public: string, message: string, signature: string, context?: string): boolean
end

return sign
