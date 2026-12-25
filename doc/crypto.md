# crypto

what cryptography cosmic uses, which library does it, and where. each
entry says whether it resists a quantum computer and what the plan is
where it does not. [`doc/design.md`] says how the libraries are built
and bound.

the libraries are two, both vendored and built into the one binary:

- **AWS-LC**: TLS (libssl), and in libcrypto the digests, HMAC, AEAD,
  X25519, Ed25519, P-256, RSA, ML-DSA, ML-KEM and big integers.
- **sha1dc**: SHA-1 with collision detection, for git objects.

and the core's own C computes the rest: SipHash, BLAKE2s,
and NaCl's XSalsa20 with its HSalsa20 (over AWS-LC's Poly1305), which
WireGuard and Tailscale's disco and DERP protocols are built on.

"quantum-safe" below means a large quantum computer does not break it.
Shor's algorithm breaks every elliptic-curve, RSA and
discrete-logarithm algorithm here. Grover's algorithm halves the
strength of a symmetric key or a hash's preimage resistance, so a
256-bit key or a SHA-256 digest stays strong. a quantum collision
search (Brassard, Høyer and Tapp) takes about 2^(n/3) time for an
n-bit digest, about 2^85 for 256 bits and 2^75 for 224, but as much
quantum-accessible memory, so it is not known to beat a classical
search in practice. both stay out of reach.

[`cosmic/crypto_doc_test.tl`] holds this page to the code: each value of
[`Key.Algorithm`], [`Hash.Algorithm`], [`Cipher.Algorithm`] and [`Jose.Algorithm`]
has a list entry here that names it in backticks.

## tls

the TLS client and server of [`cosmic.net`] ([`cosmic.tls`]), which
[`cosmic.http`]'s client uses too, are AWS-LC's libssl through
[`core/tls.c`].

by default a connection takes TLS 1.3 and a hybrid ML-KEM group only,
so it is quantum-safe or it fails. a peer that offers neither is
refused, and the error names the opt-in: `classical = true` on a
[`cosmic.http`] request, on [`Tls.CertsOptions`] or on
[`Tls.ClientOptions`], or on [`Acme.ClientOptions`] for an ACME server
such as Let's Encrypt, which offers no hybrid group yet. that option
also takes TLS 1.2 and the classical groups, after the hybrid ones. a
tailnet node's `certs` ([`cosmic.tailnet`]) keeps the two apart: `ca_classical` for
its request to the CA, `classical` for what it serves.

- **key exchange**: `COSMIC_TLS_HYBRID_GROUPS` in [`core/tls.c`]:
  X25519MLKEM768, SecP256r1MLKEM768, SecP384r1MLKEM1024. two cosmic
  ends agree on X25519MLKEM768, ML-KEM-768 joined with X25519. a
  cosmic server picks a hybrid group from its own order, even for a
  client that lists a classical group first; [`Tls.Info`]'s `group`
  says which group a connection used. quantum-safe: a recording of the
  handshake gives a quantum computer no session key. with `classical`,
  `COSMIC_TLS_GROUPS` adds X25519, P-256 and P-384 after them, and a
  peer that offers only those gets one, which is not quantum-safe.
- **TLS 1.3 ciphers**: `COSMIC_TLS13_CIPHERS`, AES-256-GCM and
  ChaCha20-Poly1305 only. AES-128-GCM, which RFC 8446 has every peer
  implement, is left out, so a peer that offers only it is refused.
  [`Tls.Info`]'s `cipher` says which one a connection used.
  quantum-safe: Grover's search halves a key's bits at most, and a
  256-bit key keeps 128 bits of margin.
- **TLS 1.2 ciphers**: only with `classical`. ECDHE with AES-256-GCM or
  ChaCha20-Poly1305 only (`COSMIC_TLS12_CIPHERS` in [`core/tls.c`]). ECDHE is classical key exchange:
  not quantum-safe.
- **signature algorithms**: AWS-LC's defaults less SHA-1
  (rsa_pkcs1_sha1, ecdsa_sha1), to sign with and to verify a peer's.
  SHA-1's collisions are practical. TLS 1.3 never agrees on SHA-1, so
  this matters for TLS 1.2.
- **certificates**: the peer's chain is checked against roots from
  Mozilla's bundle in the binary's own database: by default those of the
  authorities that issue for most of the web ([`Http.minimal_roots`]).
  the signatures in a chain are ECDSA or RSA, as the certificate
  authority chose. not quantum-safe, but a signature only has to hold
  during the handshake, so a later quantum computer cannot use a
  recording.
- **pins**: [`cosmic.http`]'s `pin` and [`Tls.ClientOptions`]'s `pin`
  are the SHA-256 of the certificate's SubjectPublicKeyInfo.
  quantum-safe.

## keys

[`cosmic.key`] signs, agrees on secrets and encapsulates them. [`cosmic.acme`],
[`cosmic.jose`] and [`cosmic.webauthn`] use its keys.

- `ed25519`: Ed25519 signatures (RFC 8032), from AWS-LC. not
  quantum-safe.
- `p256`: ECDSA over P-256 with SHA-256, from AWS-LC. each signature
  draws a new nonce. not quantum-safe.
- `rsa`: RSA PKCS #1 v1.5 with SHA-256, from AWS-LC. not quantum-safe.
- `x25519`: X25519 key agreement (RFC 7748), from AWS-LC. not
  quantum-safe.
- `ml-dsa-44`, `ml-dsa-65`, `ml-dsa-87`: ML-DSA signatures (FIPS 204),
  from AWS-LC, pure, under the empty context string. each signature
  draws fresh random bytes. quantum-safe. [`cosmic.jose`] does not sign
  with them: their JOSE names are still a draft.
- `ml-kem-768`: ML-KEM-768 key encapsulation (FIPS 203), from AWS-LC.
  signs nothing. quantum-safe. pair it with `x25519` through one HKDF
  for a hybrid agreement.

[`cosmic.jose`] and [`cosmic.webauthn`] name the same four
signatures as JOSE and COSE do:

- `ES256` (COSE -7) is ECDSA over P-256.
- `RS256` (COSE -257) is RSA PKCS #1 v1.5.
- `PS256` (COSE -37) is RSASSA-PSS with SHA-256 and a 32-byte salt. A
  JWK must name it: an RSA key that names no `alg` checks RS256 alone.
- `EdDSA` (COSE -8) is Ed25519.

[`cosmic.acme`] signs its requests, and the certificate signing request
for its certificate, with a P-256 or RSA key.

## hashes and MACs

[`cosmic.hash`] serves digests and HMAC from AWS-LC, for every
algorithm below but BLAKE2s, which is the core's own. [`cosmic.http`] checks a download's digest with any of
them.

- `unsafe-md5` and `unsafe-sha1`: for checksums and formats that name
  them, such as git's object ids. collisions are found for both today,
  so neither protects anything an attacker can choose, and the name
  says so: the plain `md5` and `sha1` are refused, the error naming
  the unsafe one. `cosmic hash` takes them by the same names.
- `sha224`, `sha256`, `sha384`, `sha512`: SHA-2. quantum-safe.
- `sha3-224`, `sha3-256`, `sha3-384`, `sha3-512`: SHA-3. quantum-safe.
- `blake2s`: BLAKE2s-256 (RFC 7693), the hash of WireGuard's Noise
  handshake; [`Hash.blake2s`] takes a key and a shorter digest, as its
  MACs do. quantum-safe.

[`cosmic.password`] hashes passwords with scrypt (RFC 7914) at N = 2^15,
r = 8 and p = 3, 32 MiB: cosmic's own C, so that a server can take it in
steps, around AWS-LC's PBKDF2 of HMAC-SHA-256. quantum-safe.

[`Hash.hkdf`] derives keys (RFC 5869). [`Hash.siphash`] is SipHash,
cosmic's own C, a keyed hash for hash tables and not for
authentication.

where cosmic itself uses them:

- `cosmic hash`'s default: SHA-512, for margin. `cosmic hash check`
  takes the SHA-2 algorithm a sums file's digests are as long as.
- [`cosmic.web.session`]'s signed cookies: HMAC-SHA-512, for margin;
  a cookie signed with HMAC-SHA-256 before is refused once. its SQLite
  store keeps the SHA-256 of each session id, not the id. quantum-safe.
- OAuth PKCE (`S256`) in [`cosmic.web.oidc`](../cosmic/web/oidc.tl) and [`cosmic.mcp`]'s OAuth
  client, the ACME dns-01 record value, and the WebAuthn relying party
  and client data hashes: SHA-256. quantum-safe.
- the root bundle and the web assets in the binary's database: each
  row keeps its SHA-256.
- [`cosmic.web.assets`] and the vendored htmx: subresource integrity,
  SHA-384 by default. quantum-safe.
- [`cosmic.srp`]: SRP-6a password proofs, with any of the hashes above
  or a caller's own, and a group of 2048 bits or more. SRP is a discrete
  logarithm problem: not quantum-safe.
- [`cosmic.git`]: object ids are SHA-1 with collision detection
  (sha1dc), and pack and index trailers are SHA-1, as git defines them.
  only SHA-1 repositories are read.
- the build: the pinned prerelease ([`bin/cosmic-bootstrap`]) and the
  prebuilt library bundles ([`bin/vendor-libs.pin`]) are pinned by
  SHA-256, and a download whose digest differs is refused. each
  vendored source's `PIN` holds the SHA-256 or SHA3-256 of the archive
  it came from. quantum-safe. some also name the upstream's OpenPGP
  signature (RSA or EdDSA, not quantum-safe), which [`bin/vendor`] checks
  with `gpgv` beside the digest.

## authenticated encryption

[`cosmic.cipher`] seals and opens messages with AWS-LC's AEAD, and
with the core's own XSalsa20 and AWS-LC's Poly1305 for NaCl's.

- `chacha20-poly1305`: ChaCha20-Poly1305 (RFC 8439), 256-bit keys.
  quantum-safe. its keys come from [`Rand.entropy`], or from X25519
  through [`Hash.hkdf`], which is not quantum-safe.
- `xchacha20-poly1305`: the same with a 24-byte nonce
  (draft-irtf-cfrg-xchacha), as WireGuard's cookie replies take it.
  quantum-safe.
- `xsalsa20-poly1305`: NaCl's secretbox, 256-bit keys and 24-byte
  nonces, laid out as Go's `nacl/secretbox` lays it out.
  [`Cipher.box_key`] derives its key from X25519 as NaCl's box does,
  for Tailscale's disco and DERP messages. the cipher is quantum-safe;
  X25519 is not.

## tailnet

[`cosmic.tailnet`] joins a tailnet as a node of its own, with its own
keys, and runs Tailscale's protocols in cosmic.

- control (ts2021): Noise_IK_25519_ChaChaPoly_BLAKE2s
  ([`cosmic.tailnet.noise`]) to the control server, X25519 alone, so
  not quantum-safe. for an `https` URL it runs inside TLS, strict by
  default, which is quantum-safe. Go's fallback to port 80 in the clear, which an
  attacker who blocks port 443 can force, is off unless
  [`Control.Options.cleartext_fallback`] asks for it.
- WireGuard ([`cosmic.tailnet.wireguard`]): Tailscale's hybrid
  handshake, Noise_IKpsk2 over X25519 with ML-KEM-768 added, which is
  quantum-safe. a peer takes it where both nodes send capability
  version 152 or past and control's map does not give the peer
  `disable-hybrid-handshakes`. cosmic sends 152
  ([`Control.CAPABILITY_VERSION`]), so its tunnels to current
  Tailscale clients and to other cosmic nodes are hybrid; to an older
  client, or where control turns it off, they are classical X25519,
  not quantum-safe. a peer cannot turn a hybrid peer classical: an
  initiation of the other kind is refused.
- DERP relays: TLS with `classical = true`, against the strict default.
  it adds no quantum safety to what it carries, WireGuard and NaCl box,
  which have none of their own.
- disco and DERP messages: NaCl's box (`xsalsa20-poly1305` under
  [`Cipher.box_key`]). not quantum-safe: X25519.

## wireguard tunnels

[`cosmic.wireguard`] runs a tunnel to any WireGuard: Noise_IKpsk2 over
X25519, ChaCha20-Poly1305 and BLAKE2s, by the tailnet's own device. it
is not quantum-safe unless the config gives the peer a `PresharedKey`,
which keeps a recorded tunnel closed to whoever breaks X25519 later.

## keys in memory

keys held in Lua are never written over. WireGuard's session keys and
handshake state, and the control and DERP Noise keys, are Lua strings,
which cannot be: a key the tailnet forgets (WireGuard's "zeroed" keys
too) stays in memory until the collector frees it and the allocator
reuses its bytes. the C core wipes only its own buffers. forward
secrecy holds against a recorded tunnel, not against a reader of the
process's memory, a core file or swap.

## randomness

[`Rand.entropy`] reads the operating system's generator (`getentropy`).
session ids, CSRF secrets, keys and nonces come from it. AWS-LC draws
for TLS, P-256 nonces and RSA keys from its own generator. [`Rand.new`]
is xoshiro256\*\*, seeded and not cryptographic: it is for shuffles,
simulations and tests.

## outside cosmic

- [`cosmic.tailscale`] asks the local tailscaled. the tunnels and
  node keys it reports are that daemon's; [`cosmic.tailnet`] is the
  node cosmic runs itself.
- a macOS binary carries an ad-hoc code signature, made by zig. it
  signs nothing a person can check: it only lets macOS run the binary.

[`Acme.ClientOptions`]: ../cosmic/acme.tl
[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/vendor-libs.pin`]: ../bin/vendor-libs.pin
[`bin/vendor`]: ../bin/vendor
[`Cipher.Algorithm`]: ../cosmic/cipher.tl
[`Cipher.box_key`]: ../cosmic/cipher.tl
[`Control.CAPABILITY_VERSION`]: ../cosmic/tailnet/control.tl
[`Control.Options.cleartext_fallback`]: ../cosmic/tailnet/control.tl
[`core/tls.c`]: ../core/tls.c
[`cosmic.acme`]: ../cosmic/acme.tl
[`cosmic.cipher`]: ../cosmic/cipher.tl
[`cosmic.git`]: ../cosmic/git.tl
[`cosmic.hash`]: ../cosmic/hash.tl
[`cosmic.http`]: ../cosmic/http/init.tl
[`cosmic.jose`]: ../cosmic/jose.tl
[`cosmic.key`]: ../cosmic/key.tl
[`cosmic.mcp`]: ../cosmic/mcp/init.tl
[`cosmic.net`]: ../cosmic/net.tl
[`cosmic.password`]: ../cosmic/password.tl
[`cosmic.srp`]: ../cosmic/srp.tl
[`cosmic.tailnet.noise`]: ../cosmic/tailnet/noise.tl
[`cosmic.tailnet.wireguard`]: ../cosmic/tailnet/wireguard/init.tl
[`cosmic.tailnet`]: ../cosmic/tailnet/init.tl
[`cosmic.tailscale`]: ../cosmic/tailscale.tl
[`cosmic.tls`]: ../cosmic/tls.tl
[`cosmic.web.assets`]: ../cosmic/web/assets.tl
[`cosmic.web.session`]: ../cosmic/web/session/init.tl
[`cosmic.webauthn`]: ../cosmic/webauthn.tl
[`cosmic.wireguard`]: ../cosmic/wireguard/init.tl
[`cosmic/crypto_doc_test.tl`]: ../cosmic/crypto_doc_test.tl
[`doc/design.md`]: design.md
[`Hash.Algorithm`]: ../cosmic/hash.tl
[`Hash.blake2s`]: ../cosmic/hash.tl
[`Hash.hkdf`]: ../cosmic/hash.tl
[`Hash.siphash`]: ../cosmic/hash.tl
[`Http.minimal_roots`]: ../cosmic/http/init.tl
[`Jose.Algorithm`]: ../cosmic/jose.tl
[`Key.Algorithm`]: ../cosmic/key.tl
[`Rand.entropy`]: ../cosmic/rand.tl
[`Rand.new`]: ../cosmic/rand.tl
[`Tls.CertsOptions`]: ../cosmic/tls.tl
[`Tls.ClientOptions`]: ../cosmic/tls.tl
[`Tls.Info`]: ../cosmic/tls.tl
