-- Ed25519 signatures (RFC 8032) at the Lua boundary, as the core
-- provides them through Monocypher, and ECDSA over P-256 (FIPS 186-5)
-- and RSA PKCS #1 v1.5 signatures (RFC 8017) as it provides them
-- through AWS-LC, and ML-DSA signatures (FIPS 204) as AWS-LC provides
-- them.
--- @kind binding

local record sign
  -- The 32-byte public key of a 32-byte seed. Raises on a seed of
  -- another length.
  ed25519_public: function(seed: string): string
  -- The 64-byte signature of message under a 32-byte seed. Raises on a
  -- seed of another length.
  ed25519: function(seed: string, message: string): string
  -- Whether signature is one of message under the public key; false for
  -- a key that is not 32 bytes or a signature that is not 64.
  ed25519_verify: function(public: string, message: string, signature: string): boolean
  -- A new 32-byte P-256 secret scalar, drawn from the system's entropy.
  -- AWS-LC ends the process when the entropy source fails.
  p256_secret: function(): string
  -- The 65-byte uncompressed public point (0x04, X, Y) of a 32-byte
  -- secret. Raises on a secret of another length or out of range.
  p256_public: function(secret: string): string
  -- The 64-byte signature (R, S) of message's SHA-256 under a 32-byte
  -- secret, by ECDSA with a nonce that mixes the secret, the digest and
  -- fresh random bytes: two signatures of one message differ. Raises as
  -- p256_public does. AWS-LC ends the process when the entropy source
  -- fails.
  p256: function(secret: string, message: string): string
  -- Whether signature is one of message under the 65-byte public point;
  -- false for any argument of the wrong size or shape.
  p256_verify: function(public: string, message: string, signature: string): boolean
  -- A new RSA key of `bits` (2048, 3072 or 4096; 2048 when nil) and
  -- e = 65537, as a DER RSAPrivateKey. Raises on other bits. AWS-LC ends
  -- the process when the entropy source fails.
  rsa_secret: function(bits?: integer): string
  -- The DER RSAPublicKey of a DER RSAPrivateKey. Raises on bytes that
  -- are none or not a consistent key (a public exponent of more than 33
  -- bits included), and on a key of fewer than 2048 bits or more than
  -- 4096 or whose modulus is not whole bytes.
  rsa_public: function(secret: string): string
  -- The PKCS #1 v1.5 signature of message's SHA-256 under a DER
  -- RSAPrivateKey, as long as the modulus. Raises as rsa_public does,
  -- and when the entropy source AWS-LC blinds with fails.
  rsa: function(secret: string, message: string): string
  -- Whether signature is one of message under the DER RSAPublicKey;
  -- false for any argument of the wrong size or shape, for a key of
  -- fewer than 2048 bits or more than 4096, and for one whose public
  -- exponent is more than 33 bits.
  rsa_verify: function(public: string, message: string, signature: string): boolean
  -- The RSASSA-PSS signature of message under a DER RSAPrivateKey: SHA-256,
  -- MGF1 over SHA-256 and a 32-byte salt drawn anew (JWS PS256), as long
  -- as the modulus. Raises as rsa does.
  rsa_pss: function(secret: string, message: string): string
  -- Whether signature is the RSASSA-PSS signature rsa_pss makes of message
  -- under the DER RSAPublicKey, its salt 32 bytes; false as rsa_verify is.
  rsa_pss_verify: function(public: string, message: string, signature: string): boolean
  -- The raw ML-DSA public key (1312, 1952 or 2592 bytes) that a
  -- 32-byte seed expands to at level (44, 65 or 87). Raises on another
  -- level or a seed of another length.
  mldsa_public: function(level: integer, seed: string): string
  -- The expanded ML-DSA private key (2560, 4032 or 4896 bytes) that a
  -- 32-byte seed expands to at level. Raises as mldsa_public does.
  mldsa_expanded: function(level: integer, seed: string): string
  -- The ML-DSA signature (2420, 3309 or 4627 bytes) of message at level
  -- under the key a 32-byte seed expands to, in the pure mode with
  -- context (empty when nil, at most 255 bytes) and hedged by fresh
  -- random bytes. Raises as mldsa_public does, and on a longer context.
  mldsa: function(level: integer, seed: string, message: string, context?: string): string
  -- Whether signature is one of message under the raw public key at
  -- level with context (empty when nil); false for any key or signature
  -- of the wrong size or shape. Raises on another level or a context of
  -- more than 255 bytes.
  mldsa_verify: function(level: integer, public: string, message: string, signature: string, context?: string): boolean
end

return sign
