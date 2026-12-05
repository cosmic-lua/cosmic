# crypto

what cryptography cosmic uses, which library does it, and where. each
entry says whether it resists a quantum computer and what the plan is
where it does not. [`doc/design.md`] says how the libraries are built
and bound.

the libraries are three, all vendored and built into the one binary:

- **AWS-LC**: TLS (libssl), and in libcrypto the digests, HMAC, AEAD,
  X25519, P-256, RSA and big integers.
- **Monocypher**: Ed25519.
- **sha1dc**: SHA-1 with collision detection, for git objects.

"quantum-safe" below means a large quantum computer does not break
it. Shor's algorithm breaks every elliptic-curve and RSA algorithm
here. Grover's algorithm halves the strength of a hash or a symmetric
key, so a 256-bit key or a SHA-256 digest stays strong.

[`cosmic/crypto_doc_test.tl`] holds this page to the code: each value of
[`Key.Alg`], [`Hash.Algorithm`], [`Cipher.Algorithm`] and [`Jose.Alg`]
has an entry here, written in backticks.

## tls

[`cosmic.http`]'s client is curl over AWS-LC. [`cosmic.net`]'s TLS
client and server ([`cosmic.tls`]) use AWS-LC's libssl through
[`core/tls.c`]. both take TLS 1.2 and 1.3.

- **key exchange**: AWS-LC's default groups, in this order:
  X25519MLKEM768, SecP256r1MLKEM768, SecP384r1MLKEM1024, X25519, P-256,
  P-384. two cosmic ends agree on X25519MLKEM768, ML-KEM-768 joined
  with X25519; [`Tls.Info`]'s `group` says which group a connection
  used. the hybrid groups are quantum-safe: a recording of the
  handshake gives a quantum computer no session key. a peer that
  offers only classical groups gets one, which is not quantum-safe.
- **TLS 1.3 ciphers**: AWS-LC's defaults, AES-GCM and
  ChaCha20-Poly1305. quantum-safe.
- **TLS 1.2 ciphers**: ECDHE with AES-GCM or ChaCha20-Poly1305 only
  (`COSMIC_TLS12_CIPHERS` in [`core/http.h`]), for curl and
  [`core/tls.c`] alike. ECDHE is classical key exchange: not
  quantum-safe.
- **certificates**: the peer's chain is checked against Mozilla's root
  bundle in the binary's own database. the signatures in a chain are
  ECDSA or RSA, as the certificate authority chose. not quantum-safe,
  but a signature only has to hold during the handshake, so a later
  quantum computer cannot use a recording.
- **pins**: [`cosmic.http`]'s `pin` and [`Tls.ClientOptions`]'s `pin`
  are the SHA-256 of a public key. quantum-safe.

plan: let a program refuse a connection that agrees on a classical
group (todo `http-tls-pq-policy-knob`).

## keys

[`cosmic.key`] signs and agrees on secrets. [`cosmic.acme`],
[`cosmic.jose`] and [`cosmic.webauthn`] use its keys.

- `ed25519`: Ed25519 signatures (RFC 8032), from Monocypher. not
  quantum-safe.
- `p256`: ECDSA over P-256 with SHA-256, from AWS-LC. each signature
  draws a new nonce. not quantum-safe.
- `rsa`: RSA PKCS #1 v1.5 with SHA-256, from AWS-LC. not quantum-safe.
- `x25519`: X25519 key agreement (RFC 7748), from AWS-LC. not
  quantum-safe.

plan: add ML-DSA keys for signatures (todo `http-key-mldsa`). AWS-LC
has ML-DSA.

[`cosmic.jose`] names the same signatures as JOSE does: `ES256` is
`p256`, `RS256` is `rsa` and `EdDSA` is `ed25519`. [`cosmic.webauthn`]
takes the same three, by their COSE numbers (-7, -257 and -8).

## hashes and MACs

[`cosmic.hash`] serves digests and HMAC from AWS-LC, for every
algorithm below. [`cosmic.http`] checks a download's digest with any of
them.

- `md5` and `sha1`: for checksums and formats that name them.
  collisions are found for both today, so neither protects anything an
  attacker can choose.
- `sha224`, `sha256`, `sha384`, `sha512`: SHA-2. quantum-safe.
- `sha3-224`, `sha3-256`, `sha3-384`, `sha3-512`: SHA-3. quantum-safe.

[`Hash.hkdf`] derives keys (RFC 5869). [`Hash.siphash`] is SipHash,
cosmic's own C, a keyed hash for hash tables and not for
authentication.

where cosmic itself uses them:

- [`cosmic.web.session`]'s signed cookies: HMAC-SHA-256. quantum-safe.
- [`cosmic.web.assets`] and the vendored htmx: subresource integrity,
  SHA-384 by default. quantum-safe.
- [`cosmic.srp`]: SRP-6a password proofs, with SHA-1, SHA-256 or
  SHA-512 and a group of 2048 bits or more. SRP is a discrete
  logarithm problem: not quantum-safe.
- [`cosmic.git`]: object ids are SHA-1 with collision detection
  (sha1dc), and pack and index trailers are SHA-1, as git defines them.
  only SHA-1 repositories are read.
- the build: the pinned prerelease ([`bin/cosmic-bootstrap`]) and the
  prebuilt library bundles ([`bin/vendor-libs.pin`]) are pinned by
  SHA-256, and a download whose digest differs is refused. each
  vendored source's `PIN` holds the SHA-256 or SHA3-256 of the archive
  it came from. quantum-safe.

## authenticated encryption

[`cosmic.cipher`] seals and opens messages with AWS-LC's AEAD.

- `chacha20-poly1305`: ChaCha20-Poly1305 (RFC 8439), 256-bit keys.
  quantum-safe. its keys come from [`Rand.entropy`], or from X25519
  through [`Hash.hkdf`], which is not quantum-safe.

## randomness

[`Rand.entropy`] reads the operating system's generator (`getentropy`).
AWS-LC seeds its own generator from the operating system. [`Rand.new`]
is xoshiro256\*\*, seeded and not cryptographic: it is for shuffles,
simulations and tests.

## outside cosmic

- [`cosmic.tailscale`] asks the local tailscaled. the WireGuard
  tunnels and the node keys are tailscaled's, not cosmic's.
- a macOS binary carries an ad-hoc code signature, made by zig. it
  signs nothing a person can check: it only lets macOS run the binary.

[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/vendor-libs.pin`]: ../bin/vendor-libs.pin
[`Cipher.Algorithm`]: ../cosmic/cipher.tl
[`core/http.h`]: ../core/http.h
[`core/tls.c`]: ../core/tls.c
[`cosmic.acme`]: ../cosmic/acme.tl
[`cosmic.cipher`]: ../cosmic/cipher.tl
[`cosmic.git`]: ../cosmic/git.tl
[`cosmic.hash`]: ../cosmic/hash.tl
[`cosmic.http`]: ../cosmic/http/init.tl
[`cosmic.jose`]: ../cosmic/jose.tl
[`cosmic.key`]: ../cosmic/key.tl
[`cosmic.net`]: ../cosmic/net.tl
[`cosmic.srp`]: ../cosmic/srp.tl
[`cosmic.tailscale`]: ../cosmic/tailscale.tl
[`cosmic.tls`]: ../cosmic/tls.tl
[`cosmic.web.assets`]: ../cosmic/web/assets.tl
[`cosmic.web.session`]: ../cosmic/web/session/init.tl
[`cosmic.webauthn`]: ../cosmic/webauthn.tl
[`cosmic/crypto_doc_test.tl`]: ../cosmic/crypto_doc_test.tl
[`doc/design.md`]: design.md
[`Hash.Algorithm`]: ../cosmic/hash.tl
[`Hash.hkdf`]: ../cosmic/hash.tl
[`Hash.siphash`]: ../cosmic/hash.tl
[`Jose.Alg`]: ../cosmic/jose.tl
[`Key.Alg`]: ../cosmic/key.tl
[`Rand.entropy`]: ../cosmic/rand.tl
[`Rand.new`]: ../cosmic/rand.tl
[`Tls.ClientOptions`]: ../cosmic/tls.tl
[`Tls.Info`]: ../cosmic/tls.tl
