-- Authenticated encryption and X25519 key agreement at the Lua boundary,
-- as the core provides them. Every fallible function returns its value,
-- or nil and a Failure (core/fail.h's cosmic_failure) on the failures its
-- comment names. Any other failure of the library (out of memory, no entropy to blind an
-- X25519 computation with) raises, from every function here.
--- @kind binding

local type Failure = require("cosmic.failure")

local record cipher
  -- `plaintext` encrypted and authenticated, with `aad`, under `key` and
  -- `nonce`: the ciphertext, as long as the plaintext, then the 16-byte
  -- tag. The algorithms: chacha20-poly1305, of a 32-byte key and a
  -- 12-byte nonce; xchacha20-poly1305, of a 32-byte key and a 24-byte
  -- nonce; and xsalsa20-poly1305 (NaCl's secretbox), of a 32-byte key and
  -- a 24-byte nonce, which writes the tag before the ciphertext and takes
  -- no aad. Raises when no algorithm has that name, the key or nonce is
  -- not the algorithm's length, or xsalsa20-poly1305 is given a non-empty
  -- aad. With `prefix`, the result is `prefix` then that, made in one
  -- piece. With `rest`, the message sealed is `plaintext`, then `rest`
  -- from byte `first` to byte `last` (all of it where nil), then `pad`
  -- zero bytes (none where nil), joined in no Lua string. Raises for a
  -- range outside `rest`, which may be empty (`last` one before `first`).
  seal: function(algorithm: string, key: string, nonce: string, plaintext: string, aad?: string,
    prefix?: string, rest?: string, first?: integer, last?: integer, pad?: integer): string
  -- The plaintext of what `seal` gave for the same algorithm, key,
  -- nonce and aad, read from byte `from` of `sealed` (1 where nil) on;
  -- nil and a Failure when that is shorter than a tag or does not
  -- authenticate. Raises as `seal` does, and for a `from` outside 1 to
  -- one past `sealed`'s end.
  open: function(algorithm: string, key: string, nonce: string, sealed: string, aad?: string,
    from?: integer): (string) | (nil, Failure)
  -- The 32-byte public key of a 32-byte private key, which is clamped as
  -- RFC 7748 says. Raises on a private key of another length.
  x25519_public: function(private: string): string
  -- The 32-byte secret a private key and a peer's public key share; nil
  -- and a Failure when the peer's key is a point of low order, whose
  -- secret is all zero bytes. Raises when either is not 32 bytes.
  x25519: function(private: string, peer_public: string): (string) | (nil, Failure)
  -- NaCl's box key (crypto_box_beforenm) of a 32-byte X25519 shared
  -- secret: its HSalsa20 under a zero nonce. Raises on another length.
  box_key: function(shared: string): string
  -- The 1184-byte ML-KEM-768 encapsulation key (FIPS 203) a 64-byte seed
  -- d || z expands to. Raises on a seed of another length.
  mlkem_public: function(seed: string): string
  -- The 2400-byte decapsulation key, in FIPS 203's expanded form, a
  -- 64-byte seed expands to: secret, and a Lua string, which nothing
  -- wipes. Raises as mlkem_public does.
  mlkem_expanded: function(seed: string): string
  -- A 1088-byte ciphertext and the 32-byte secret it carries to the
  -- holder of `public`; with `randomness`, FIPS 203's 32 bytes m, made
  -- from it (for NIST's vectors alone). nil and a Failure for a key not 1184
  -- bytes or that fails FIPS 203's modulus check. Raises on randomness of
  -- another length.
  mlkem_encapsulate: function(public: string, randomness?: string): (string, string) | (nil, Failure)
  -- The 32-byte secret `ciphertext` carries under `seed`, a 64-byte
  -- seed. A ciphertext made for another key gives another secret (FIPS
  -- 203's implicit rejection), not a failure. nil and a Failure for a ciphertext
  -- not 1088 bytes. Raises on a seed of another size.
  mlkem_decapsulate: function(seed: string, ciphertext: string): (string) | (nil, Failure)
  -- The same under a 2400-byte expanded decapsulation key, for NIST's
  -- vectors. Raises on a key of another size, or one whose hash does not
  -- check.
  mlkem_decapsulate_expanded: function(expanded: string, ciphertext: string): (string) | (nil, Failure)
end

return cipher
