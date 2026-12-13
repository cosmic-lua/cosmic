-- Authenticated encryption and X25519 key agreement at the Lua boundary,
-- as the core provides them. Every fallible function returns `value, ""`
-- on success and `nil, error` on the failures its comment names. Any
-- other failure of the library (out of memory, no entropy to blind an
-- X25519 computation with) raises, from every function here.
--- @kind binding

local record cipher
  -- `plaintext` encrypted and authenticated, with `aad`, under `key` and
  -- `nonce`: the ciphertext, as long as the plaintext, then the 16-byte
  -- tag. The one algorithm is chacha20-poly1305, of a 32-byte key and a
  -- 12-byte nonce. Raises when no algorithm has that name, or the key or
  -- nonce is not the algorithm's length.
  seal: function(algorithm: string, key: string, nonce: string, plaintext: string, aad?: string): string
  -- The plaintext of what `seal` gave for the same algorithm, key,
  -- nonce and aad; nil, error when `sealed` is shorter than a tag or does
  -- not authenticate. Raises as `seal` does.
  open: function(algorithm: string, key: string, nonce: string, sealed: string, aad?: string): string?, string
  -- The 32-byte public key of a 32-byte private key, which is clamped as
  -- RFC 7748 says. Raises on a private key of another length.
  x25519_public: function(private: string): string
  -- The 32-byte secret a private key and a peer's public key share; nil,
  -- error when the peer's key is a point of low order, whose secret is
  -- all zero bytes. Raises when either is not 32 bytes.
  x25519: function(private: string, peer_public: string): string?, string
  -- The 1184-byte ML-KEM-768 encapsulation key (FIPS 203) a 64-byte seed
  -- d || z expands to. Raises on a seed of another length.
  mlkem_public: function(seed: string): string
  -- The 2400-byte decapsulation key, in FIPS 203's expanded form, a
  -- 64-byte seed expands to: secret, and a Lua string, which nothing
  -- wipes. Raises as mlkem_public does.
  mlkem_expanded: function(seed: string): string
  -- A 1088-byte ciphertext and the 32-byte secret it carries to the
  -- holder of `public`; with `randomness`, FIPS 203's 32 bytes m, made
  -- from it (for NIST's vectors alone). nil, error for a key not 1184
  -- bytes or that fails FIPS 203's modulus check. Raises on randomness of
  -- another length.
  mlkem_encapsulate: function(public: string, randomness?: string): string?, string
  -- The 32-byte secret `ciphertext` carries under `seed`, a 64-byte
  -- seed. A ciphertext made for another key gives another secret (FIPS
  -- 203's implicit rejection), not a failure. nil, error for a ciphertext
  -- not 1088 bytes. Raises on a seed of another size.
  mlkem_decapsulate: function(seed: string, ciphertext: string): string?, string
  -- The same under a 2400-byte expanded decapsulation key, for NIST's
  -- vectors. Raises on a key of another size, or one whose hash does not
  -- check.
  mlkem_decapsulate_expanded: function(expanded: string, ciphertext: string): string?, string
end

return cipher
